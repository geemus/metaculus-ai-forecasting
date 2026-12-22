#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'lib/asknews'
require_relative 'lib/script_helpers'

post_id = ARGV[0] || raise('post id argument is required')

question = fetch_question(post_id)
exit if should_skip_forecast?(question, post_id)

CATEGORIES = %w[
  Business
  Climate
  Crime
  Culture
  Entertainment
  Environment
  Finance
  Health
  Military
  Politics
  Science
  Sports
  Technology
  World
].freeze

NEWS_MODEL = 'anthropic/claude-haiku-5.5'

filter_prompt = ERB.new(<<~FILTER_PROMPT_TEMPLATE, trim_mode: '-').result(binding)
  You are an expert researcher preparing to research this forecast question:

  <question>
  <%= question.title %>
  </question>

  Background:
  <background>
  <%= question.background %>
  </background>

  The news you find will inform a probability forecast. You must surface a balanced picture covering BOTH:
  - Factors that INCREASE the probability of the forecasted outcome
  - Factors that DECREASE the probability (mitigation, resilience, opposing trends)

  Prefer queries about empirical developments, expert assessments, and real-world data over speculative opinion pieces or AI-generated predictions.

  Before responding, consider:
  - What are the 2-3 strongest arguments on each side of this question?
  - What types of recent news would update your assessment in either direction?

  Then write a search query that covers both sides evenly.

  Provide the search query as a comma-separated keyword list inside `<query>...</query>` tags.
  Provide up to 3 relevant categories from [#{CATEGORIES.join(', ')}] inside `<categories>...</categories>` tags.
FILTER_PROMPT_TEMPLATE

Formatador.display "\n[bold][green]# News: Generating Filters[#{NEWS_MODEL}](#{post_id})…[/] "
filters_json = cache(post_id, 'news_filters.json') do
  llm = OpenRouter.new(
    model: NEWS_MODEL,
    system: ''
  )
  filters = llm.eval({ role: 'user', content: filter_prompt })
  puts filters.content
  query = filters.extracted_content('query')
  raise 'response has no search query' if query.to_s.empty?

  categories = filters.extracted_content('categories').to_s.split(', ')
  categories.select! { |category| CATEGORIES.include?(category) } # ignore category hallucinations
  { categories: categories, query: query, model: NEWS_MODEL, fallback: false }.to_json
rescue StandardError => e
  # A refused or unparseable response must not stop the forecast: search for
  # the question title across all categories instead.
  Formatador.display_line "\n[yellow]# News: filters unavailable, searching by question title(#{post_id}): #{e.message}[/]"
  puts filters&.data
  { categories: [], query: question.title, model: NEWS_MODEL, fallback: true }.to_json
end
filters = JSON.parse(filters_json)
query_display = filters['query'] || '(none)'
categories_display = (filters['categories'] || []).join(', ')
categories_display = '(none)' if categories_display.empty?
Formatador.display "[blue]Query: #{query_display}[/] | [blue]Categories: #{categories_display}[/]\n"

Formatador.display "\n[bold][green]# News: Searching(#{post_id})…[/] "
news_path = cache_path(post_id, 'news.json')
news = if File.exist?(news_path)
         JSON.parse(File.read(news_path))
       else
         # Saved with the articles, and so in the run record, to let later
         # analysis compare news models and count fallback searches.
         AskNews.new.search_news(filters.slice('categories', 'query'))&.merge('search' => filters)
       end

# On AskNews failure, write no news artifacts so the next run retries the
# search instead of a blank result being cached (in tmp/ and in CI) forever.
# Downstream stages treat missing news as "no news" (see load_cached_news).
if news.nil?
  Formatador.display_line "\n[yellow]# News: unavailable, skipping(#{post_id})[/]"
  exit
end
cache_write(post_id, 'news.json', news.to_json)

BLOCKLISTED_DOMAINS = %w[
  ren.tv tsargrad.tv epochtimes.com
].freeze

# One seen-set across blocks, latest first, so an article returned by both
# searches is kept only in the latest block.
seen = Set.new
blocks = AskNews.blocks(news).transform_values do |block_articles|
  block_articles.select do |a|
    source_url = a['source_url'] || ''
    next false if BLOCKLISTED_DOMAINS.any? { |domain| source_url.include?(domain) }
    next false if (a['summary'] || '').include?('[truncated:')

    title = (a['eng_title'] || '').downcase.gsub(/[^a-z0-9\s]/, '')
    seen.add?("#{a['source_id']}::#{title[0..80]}")
  end.first(10)
end

news_prompt = ERB.new(<<~NEWS_PROMPT_TEMPLATE, trim_mode: '-')
  Forecast Related News:

  ## Developments in the last 48 hours
  <recent_articles>
  <%- if blocks['latest'].empty? -%>
  No coverage in the last 48 hours.
  <%- end -%>
  <%- blocks['latest'].each do |article| -%>
  <%= render_article.call(article) -%>
  <%- end -%>
  </recent_articles>

  ## Background coverage
  <background_articles>
  <%- blocks['archive'].each do |article| -%>
  <%= render_article.call(article) -%>
  <%- end -%>
  </background_articles>
NEWS_PROMPT_TEMPLATE

render_article = lambda do |article|
  <<~ARTICLE
    <article>
    Title: #{article['eng_title']}
    Source: [#{article['source_id']}](#{article['article_url']})
    Publish Date: #{article['pub_date']}
    Summary: #{article['summary']}
    </article>
  ARTICLE
end

news_md = news_prompt.result(binding)
cache_write(post_id, 'outputs/news.md', news_md)
puts news_md

Formatador.display "\n[bold][green]# News: Summarizing(#{post_id})…[/] "
news_summary = cache(post_id, 'outputs/news_summary.md') do
  llm = OpenRouter.new(
    model: NEWS_MODEL,
    system: 'You are a research assistant summarizing news for a forecasting pipeline. Be concise and factual, ' \
            'and include developments that cut against the apparent trend as well as those that support it.'
  )
  summary_prompt = <<~PROMPT
    Summarize these news articles into a brief roundup for this forecast question:

    <question>
    #{question.title}
    </question>

    The articles come in two blocks:
    developments from the last 48 hours, and background coverage. Include:
    - First, what the last-48-hours block reports that bears on the question — or state plainly that it has no recent coverage
    - Article count and date range for the background block
    - 2-3 key themes across the background coverage
    - The 2-3 most relevant articles for the forecast question (with titles)

    #{news_md}

    Format your response as:
    <news_summary>
    [Your summary here — 4-6 sentences total]
    </news_summary>
  PROMPT
  summary = llm.eval({ role: 'user', content: summary_prompt })
  summary_text = summary.extracted_content('news_summary')

  # Log search metadata for debugging (not included in cached output)
  query = filters['query']
  cats = (filters['categories'] || []).join(', ')
  Formatador.display "[blue]Search query: \"#{query}\" | Categories: #{cats}[/]\n" if (query && !query.empty?) || (cats && !cats.empty?)

  summary_text
rescue StandardError => e
  # The summary only feeds the pipeline comment and run record; the comment
  # says no summary is available when it is blank.
  Formatador.display_line "\n[yellow]# News: summary unavailable(#{post_id}): #{e.message}[/]"
  ''
end
puts news_summary

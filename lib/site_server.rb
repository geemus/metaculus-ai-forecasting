# frozen_string_literal: true

require 'socket'
require 'uri'

# Minimal static file server for viewing the built site locally (site.rb
# --serve). The page loads its data with fetch(), which browsers block over
# file://, and WEBrick is no longer bundled with Ruby, so this avoids needing
# another gem or Python. GET and HEAD only; binds to localhost.
class SiteServer
  TYPES = {
    '.html' => 'text/html; charset=utf-8',
    '.js' => 'text/javascript; charset=utf-8',
    '.css' => 'text/css; charset=utf-8',
    '.json' => 'application/json; charset=utf-8',
    '.svg' => 'image/svg+xml',
    '.png' => 'image/png'
  }.freeze

  attr_reader :root, :port

  def initialize(root, port: 8080, host: '127.0.0.1')
    @root = File.realpath(root)
    @port = port
    @host = host
  end

  def start
    server = TCPServer.new(@host, port)
    loop { Thread.new(server.accept) { |client| handle(client) } }
  rescue Interrupt
    nil
  ensure
    server&.close
  end

  def handle(client)
    method, target = client.gets.to_s.split
    nil while (line = client.gets) && line != "\r\n"
    status, type, body = response(method, target)
    client.write("HTTP/1.1 #{status}\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\n" \
                 "Cache-Control: no-cache\r\nConnection: close\r\n\r\n")
    client.write(body) unless method == 'HEAD'
  rescue StandardError
    nil
  ensure
    client.close
  end

  # [status line, content type, body] for a request.
  def response(method, target)
    return ['405 Method Not Allowed', 'text/plain', 'Method not allowed'] unless %w[GET HEAD].include?(method)

    path = resolve(target.to_s)
    return ['404 Not Found', 'text/plain', 'Not found'] unless path

    ['200 OK', TYPES.fetch(File.extname(path), 'application/octet-stream'), File.binread(path)]
  end

  # The file under root for a request target, or nil if it is missing or
  # would escape root.
  def resolve(target)
    rel = URI.decode_www_form_component(target.split(/[?#]/, 2).first.to_s)
    rel = '/index.html' if rel.empty? || rel == '/'
    path = File.expand_path(".#{rel}", root)
    return nil unless path.start_with?("#{root}/") && File.file?(path)

    File.realpath(path).start_with?("#{root}/") ? path : nil
  rescue ArgumentError, SystemCallError
    nil
  end
end

# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/site_server'
require 'net/http'

class TestSiteServer < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@dir, 'site', 'data'))
    File.write(File.join(@dir, 'site', 'index.html'), '<html>')
    File.write(File.join(@dir, 'site', 'data', 'index.json'), '{}')
    File.write(File.join(@dir, 'secret.txt'), 'secret')
    @server = SiteServer.new(File.join(@dir, 'site'))
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_serves_index_for_root_and_files_with_types
    assert_equal ['200 OK', 'text/html; charset=utf-8', '<html>'], @server.response('GET', '/')
    assert_equal ['200 OK', 'application/json; charset=utf-8', '{}'], @server.response('GET', '/data/index.json?x=1')
  end

  def test_refuses_paths_outside_root
    assert_equal '404 Not Found', @server.response('GET', '/../secret.txt').first
    assert_equal '404 Not Found', @server.response('GET', '/%2e%2e/secret.txt').first
    assert_equal '404 Not Found', @server.response('GET', '/data').first
  end

  def test_refuses_symlinks_out_of_root
    File.symlink(File.join(@dir, 'secret.txt'), File.join(@dir, 'site', 'link.txt'))
    assert_equal '404 Not Found', @server.response('GET', '/link.txt').first
  end

  def test_only_get_and_head
    assert_equal '405 Method Not Allowed', @server.response('POST', '/').first
  end

  def test_serves_over_http
    port = TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] }
    server = SiteServer.new(File.join(@dir, 'site'), port: port)
    thread = Thread.new { server.start }
    response = nil
    50.times do
      response = Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/data/index.json"))
      break
    rescue Errno::ECONNREFUSED
      Thread.pass
    end
    assert_equal '200', response.code
    assert_equal '{}', response.body
  ensure
    thread&.kill
  end
end

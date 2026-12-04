require "test_helper"

require "down/net_http"
require "http"

require "stringio"
require "zlib"
require "socket"
require "json"
require "base64"
require "openssl"
require "tmpdir"

describe Down do
  # Serves a fixed raw HTTP response, for cases Puma won't produce.
  def with_raw_server(response, host: "127.0.0.1")
    server = TCPServer.new(host, 0)
    thread = Thread.new do
      socket = server.accept
      nil until [nil, "\r\n"].include?(socket.gets)
      socket.write(response)
      socket.close
    end
    yield "http://#{host.include?(":") ? "[#{host}]" : host}:#{server.addr[1]}/"
  ensure
    thread&.kill
    server&.close
  end

  # Serves a fixed response over TLS, yielding the server URL and the path to
  # its self-signed certificate, which is valid for localhost.
  def with_tls_server(max_version: nil)
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version    = 2
    cert.serial     = 1
    cert.subject    = cert.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after  = Time.now + 3600
    extensions = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension extensions.create_extension("basicConstraints", "CA:TRUE", true)
    cert.add_extension extensions.create_extension("subjectAltName", "DNS:localhost")
    cert.sign(key, OpenSSL::Digest.new("SHA256"))

    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key  = key
    context.max_version = max_version if max_version

    tcp_server = TCPServer.new("127.0.0.1", 0)
    server = OpenSSL::SSL::SSLServer.new(tcp_server, context)
    thread = Thread.new do
      loop do
        socket = server.accept
        nil until [nil, "\r\n"].include?(socket.gets)
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc")
        socket.close
      rescue OpenSSL::SSL::SSLError, SystemCallError, EOFError
        # failed handshake, keep accepting
      end
    end

    Dir.mktmpdir do |dir|
      cert_path = File.join(dir, format("%08x.0", cert.subject.hash)) # name OpenSSL looks up in a directory
      File.write(cert_path, cert.to_pem)

      yield "https://localhost:#{tcp_server.addr[1]}/", cert_path
    end
  ensure
    thread&.kill
    tcp_server&.close
  end

  # Same server as $httpbin, but a different origin (host differs).
  def cross_origin_url
    "#{$httpbin.sub("localhost", "127.0.0.1")}/get"
  end

  describe "#download" do
    it "downloads content from url" do
      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/#{20*1024}?seed=0")
      assert_equal HTTP.get("#{$httpbin}/bytes/#{20*1024}?seed=0").to_s, tempfile.read

      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/#{1024}?seed=0")
      assert_equal HTTP.get("#{$httpbin}/bytes/#{1024}?seed=0").to_s, tempfile.read
    end

    it "returns a Tempfile" do
      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/#{20*1024}")
      assert_instance_of Tempfile, tempfile

      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/#{1024}")
      assert_instance_of Tempfile, tempfile
    end

    it "saves Tempfile to disk" do
      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/#{20*1024}")
      assert File.exist?(tempfile.path)

      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/#{1024}")
      assert File.exist?(tempfile.path)
    end

    it "opens the Tempfile in binary mode" do
      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/#{20*1024}")
      assert tempfile.binmode?

      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/#{1024}")
      assert tempfile.binmode?
    end

    it "gives the Tempfile a file extension" do
      tempfile = Down::NetHttp.download("#{$httpbin}/robots.txt")
      assert_equal ".txt", File.extname(tempfile.path)

      tempfile = Down::NetHttp.download("#{$httpbin}/robots.txt?foo=bar")
      assert_equal ".txt", File.extname(tempfile.path)

      tempfile = Down::NetHttp.download("#{$httpbin}/redirect-to?url=#{$httpbin}/robots.txt")
      assert_equal ".txt", File.extname(tempfile.path)

      tempfile = Down::NetHttp.download("#{$httpbin}/robots.txt", extension: "foo")
      assert_equal ".foo", File.extname(tempfile.path)
    end

    it "accepts custom tempfile name" do
      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/100", tempfile_name: "custom-prefix")
      assert_match(/custom-prefix/, tempfile.path)
    end

    it "preserves file extension with custom tempfile name" do
      tempfile = Down::NetHttp.download("#{$httpbin}/robots.txt", tempfile_name: "my-file")
      assert_match(/my-file.*\.txt\z/, tempfile.path)
    end

    it "accepts an URI object" do
      tempfile = Down::NetHttp.download(URI("#{$httpbin}/bytes/100"))
      assert_equal 100, tempfile.size
    end

    it "uses a default User-Agent" do
      tempfile = Down::NetHttp.download("#{$httpbin}/user-agent")
      assert_equal "Down/#{Down::VERSION}", JSON.parse(tempfile.read)["user-agent"]
    end

    it "accepts max size" do
      error = assert_raises(Down::TooLarge) do
        Down::NetHttp.download("#{$httpbin}/bytes/10", max_size: 5)
      end
      assert_match "file is too large (0MB, max is 0MB)", error.message

      assert_raises(Down::TooLarge) do
        Down::NetHttp.download("#{$httpbin}/stream-bytes/10", max_size: 5)
      end

      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/10", max_size: 10)
      assert File.exist?(tempfile.path)

      tempfile = Down::NetHttp.download("#{$httpbin}/stream-bytes/10", max_size: 15)
      assert File.exist?(tempfile.path)
    end

    it "accepts content length proc" do
      Down::NetHttp.download "#{$httpbin}/bytes/100",
        content_length_proc: ->(n) { @content_length = n }

      assert_equal 100, @content_length
    end

    it "accepts progress proc" do
      Down::NetHttp.download "#{$httpbin}/stream-bytes/100?chunk_size=10",
        progress_proc: ->(n) { (@progress ||= []) << n }

      assert_equal [10, 20, 30, 40, 50, 60, 70, 80, 90, 100], @progress
    end

    it "detects and applies basic authentication from URL" do
      tempfile = Down::NetHttp.download("#{$httpbin.sub("http://", '\0user:password@')}/basic-auth/user/password")
      assert_equal true, JSON.parse(tempfile.read)["authenticated"]
    end

    it "follows redirects" do
      tempfile = Down::NetHttp.download("#{$httpbin}/redirect/1")
      assert_equal "#{$httpbin}/get", JSON.parse(tempfile.read)["url"]
      tempfile = Down::NetHttp.download("#{$httpbin}/redirect/2")
      assert_equal "#{$httpbin}/get", JSON.parse(tempfile.read)["url"]
      assert_raises(Down::TooManyRedirects) { Down::NetHttp.download("#{$httpbin}/redirect/3") }

      tempfile = Down::NetHttp.download("#{$httpbin}/redirect/3", max_redirects: 3)
      assert_equal "#{$httpbin}/get", JSON.parse(tempfile.read)["url"]
      assert_raises(Down::TooManyRedirects) { Down::NetHttp.download("#{$httpbin}/redirect/4", max_redirects: 3) }

      tempfile = Down::NetHttp.download("#{$httpbin}/absolute-redirect/1")
      assert_equal "#{$httpbin}/get", JSON.parse(tempfile.read)["url"]
      tempfile = Down::NetHttp.download("#{$httpbin}/relative-redirect/1")
      assert_equal "#{$httpbin}/get", JSON.parse(tempfile.read)["url"]

    end

    it "forwards cookies on same-origin redirects without attributes" do
      tempfile = Down::NetHttp.download("#{$httpbin}/cookies/set?foo=bar&baz=quux", headers: { "Cookie" => "user=value; foo=old" })
      assert_equal "user=value; foo=bar; baz=quux", JSON.parse(tempfile.read)["headers"]["Cookie"]
    end

    it "doesn't forward cookies on cross-origin redirects" do
      tempfile = Down::NetHttp.download("#{$httpbin}/cookies/set?session=injected&admin=true&url=#{CGI.escape(cross_origin_url)}")
      assert_nil JSON.parse(tempfile.read)["headers"]["Cookie"]
    end

    it "doesn't forward cookies collected on same-origin redirects to other origins" do
      target = "#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}"
      tempfile = Down::NetHttp.download("#{$httpbin}/cookies/set?session=injected&url=#{CGI.escape(target)}", headers: { "Cookie" => "user=value" }, auth_on_redirect: true)
      assert_equal "user=value", JSON.parse(tempfile.read)["headers"]["Cookie"]
    end

    it "removes Cookie header on cross-origin redirects" do
      tempfile = Down::NetHttp.download("#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}", headers: { "cookie" => "user=value" })
      assert_nil JSON.parse(tempfile.read)["headers"]["Cookie"]
    end

    it "preserves Cookie header on cross-origin redirects, when asked" do
      tempfile = Down::NetHttp.download("#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}", headers: { "Cookie" => "user=value" }, auth_on_redirect: true)
      assert_equal "user=value", JSON.parse(tempfile.read)["headers"]["Cookie"]
    end

    it "removes Authorization header on  redirects" do
      tempfile = Down::NetHttp.download("#{$httpbin}/redirect/1", headers: {"Authorization" => "Basic dXNlcjpwYXNzd29yZA=="})
      assert_nil JSON.parse(tempfile.read)["headers"]["Authorization"]
    end

    it "removes Basic Auth credentials header on absolute redirects" do
      tempfile = Down::NetHttp.download("#{$httpbin.sub("http://", '\0user:password@')}/absolute-redirect/1", )
      assert_nil JSON.parse(tempfile.read)["headers"]["Authorization"]

      tempfile = Down::NetHttp.download("#{$httpbin}/absolute-redirect/1", http_basic_authentication: ["user", "password"])
      assert_nil JSON.parse(tempfile.read)["headers"]["Authorization"]
    end

    it "preserves Basic Auth credentials header on relative redirects" do
      tempfile = Down::NetHttp.download("#{$httpbin.sub("http://", '\0user:password@')}/relative-redirect/1", )
      assert_equal "Basic dXNlcjpwYXNzd29yZA==", JSON.parse(tempfile.read)["headers"]["Authorization"]
    end

    it "removes Basic Auth credentials header on relative redirects to another host" do
      location = cross_origin_url.sub("http:", "") # network-path reference
      tempfile = Down::NetHttp.download("#{$httpbin.sub("http://", '\0user:password@')}/redirect-to?url=#{CGI.escape(location)}")
      assert_nil JSON.parse(tempfile.read)["headers"]["Authorization"]
    end

    it "preserves Authorization header on redirect, when asked" do
      tempfile = Down::NetHttp.download("#{$httpbin.sub("http://", '\0user:password@')}/redirect/1", auth_on_redirect:true )
      assert_equal "Basic dXNlcjpwYXNzd29yZA==", JSON.parse(tempfile.read)["headers"]["Authorization"]
    end

    # I don't know how to test that the proxy is actually used
    it "accepts proxy" do
      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/100", proxy: $httpbin)
      assert_equal 100, tempfile.size

      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/100", proxy: $httpbin.sub("http://", '\0user:password@'))
      assert_equal 100, tempfile.size

      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/100", proxy: URI($httpbin.sub("http://", '\0user:password@')))
      assert_equal 100, tempfile.size
    end

    it "accepts request headers" do
      tempfile = Down::NetHttp.download("#{$httpbin}/headers", headers: { "Key" => "Value" })
      assert_equal "Value", JSON.parse(tempfile.read)["headers"]["Key"]
    end

    it "accepts :http_basic_authentication option" do
      tempfile = Down::NetHttp.download("#{$httpbin}/basic-auth/user/password", http_basic_authentication: ["user", "password"])
      assert_equal true, JSON.parse(tempfile.read)["authenticated"]
    end

    it "accepts other proxy options" do
      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/100", proxy: false)
      assert_equal 100, tempfile.size

      tempfile = Down::NetHttp.download("#{$httpbin}/bytes/100", proxy_http_basic_authentication: [$httpbin, "user", "password"])
      assert_equal 100, tempfile.size
    end

    it "adds #url and #headers" do
      tempfile = Down::NetHttp.download("#{$httpbin}/redirect-to?url=#{CGI.escape("#{$httpbin}/response-headers?Key=Value")}")
      assert_equal "#{$httpbin}/response-headers?Key=Value", tempfile.url
      assert_equal "Value", tempfile.headers["Key"]
      assert_equal "application/json", tempfile.headers["Content-Type"]

      tempfile = Down::NetHttp.download("#{$httpbin.sub("http://", '\0user:password@')}/get")
      assert_equal "#{$httpbin}/get", tempfile.url
    end

    it "adds deprecated OpenURI::Meta methods" do
      headers = "Key=Value&Last-Modified=#{CGI.escape("Wed, 21 Oct 2015 07:28:00 GMT")}&Content-Encoding=#{CGI.escape("Foo, BAR")}"
      tempfile = Down::NetHttp.download("#{$httpbin}/redirect-to?url=#{CGI.escape("#{$httpbin}/response-headers?#{headers}")}")

      warnings = []
      Kernel.stubs(:warn).with { |message, **| warnings << message }

      assert_equal "Value", tempfile.meta["key"]
      assert_equal "application/json", tempfile.meta["content-type"]
      assert_equal ["Value"], tempfile.metas["key"]
      assert_equal URI("#{$httpbin}/response-headers?#{headers}"), tempfile.base_uri
      assert_equal ["200", "OK"], tempfile.status
      assert_equal Time.utc(2015, 10, 21, 7, 28, 0), tempfile.last_modified
      assert_equal ["foo", "bar"], tempfile.content_encoding

      assert_equal [
        "Down::NetHttp::DownloadedFile#meta is deprecated and will be removed in Down 7.0, use #headers instead.",
        "Down::NetHttp::DownloadedFile#meta is deprecated and will be removed in Down 7.0, use #headers instead.",
        "Down::NetHttp::DownloadedFile#metas is deprecated and will be removed in Down 7.0, use #headers instead.",
        "Down::NetHttp::DownloadedFile#base_uri is deprecated and will be removed in Down 7.0, use #url instead.",
        "Down::NetHttp::DownloadedFile#status is deprecated and will be removed in Down 7.0.",
        "Down::NetHttp::DownloadedFile#last_modified is deprecated and will be removed in Down 7.0, use #headers instead.",
        "Down::NetHttp::DownloadedFile#content_encoding is deprecated and will be removed in Down 7.0, use #headers instead.",
      ], warnings

      tempfile = Down::NetHttp.download("#{$httpbin}/get")
      assert_nil tempfile.last_modified
      assert_equal [], tempfile.content_encoding
    end

    it "warns about deprecated OpenURI::Meta methods from the caller" do
      tempfile = Down::NetHttp.download("#{$httpbin}/get")
      error = assert_raises(RuntimeError) { tempfile.meta } # test/support/warnings.rb raises on our warnings
      assert_match "#{__FILE__}:#{__LINE__ - 1}: warning: Down::NetHttp::DownloadedFile#meta is deprecated", error.message
    end

    it "adds #charset extracted from Content-Type" do
      tempfile = Down::NetHttp.download("#{$httpbin}/encoding/utf8")
      assert_equal "utf-8", tempfile.charset

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Type=#{CGI.escape('Text/Plain; Charset="UTF-8"')}")
      assert_equal "utf-8", tempfile.charset

      tempfile = Down::NetHttp.download("#{$httpbin}/image/png")
      assert_nil tempfile.charset
    end

    it "defaults #charset to UTF-8 for text types" do
      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Type=Text/Plain")
      assert_equal "utf-8", tempfile.charset
      assert_equal Encoding::UTF_8, tempfile.read.encoding

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Type=application/json")
      assert_nil tempfile.charset
      assert_equal Encoding::BINARY, tempfile.read.encoding
    end

    it "reads content in encoding specified by charset" do
      tempfile = Down::NetHttp.download("#{$httpbin}/encoding/utf8")
      assert_equal Encoding::UTF_8, tempfile.read.encoding
      assert tempfile.binmode?

      tempfile = Down::NetHttp.download("#{$httpbin}/image/png")
      assert_equal Encoding::BINARY, tempfile.read.encoding

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Type=#{CGI.escape("text/plain; charset=unknown")}")
      assert_equal Encoding::BINARY, tempfile.read.encoding
    end

    it "deletes the Tempfile when download fails" do
      tempfile = Tempfile.new("down")
      Tempfile.expects(:new).returns(tempfile)

      assert_raises(Down::TooLarge) { Down::NetHttp.download("#{$httpbin}/stream-bytes/100", max_size: 50) }
      assert_nil tempfile.path
    end

    it "applies default options" do
      net_http = Down::NetHttp.new(headers: { "User-Agent" => "Janko" })
      tempfile = net_http.download("#{$httpbin}/user-agent")
      assert_equal "Janko", JSON.parse(tempfile.read)["user-agent"]
    end

    it "adds #original_filename extracted from Content-Disposition" do
      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Disposition=inline;%20filename=\"my%20filename.ext\"")
      assert_equal "my filename.ext", tempfile.original_filename

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Disposition=inline;%20filename=\"my%2520filename.ext\"")
      assert_equal "my filename.ext", tempfile.original_filename

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Disposition=inline;%20filename=my%2520filename.ext; size=3718678")
      assert_equal "my filename.ext", tempfile.original_filename

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Disposition=inline;%20filename=\"ascii%20filename.ext\"%3B%20filename*=UTF-8''utf8%2520filename.ext")
      assert_equal "utf8 filename.ext", tempfile.original_filename
    end

    it "adds #original_filename extracted from URI path if Content-Disposition is blank" do
      tempfile = Down::NetHttp.download("#{$httpbin}/robots.txt")
      assert_equal "robots.txt", tempfile.original_filename

      tempfile = Down::NetHttp.download("#{$httpbin}/basic-auth/user/pass%20word", http_basic_authentication: ["user", "pass word"])
      assert_equal "pass word", tempfile.original_filename

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Disposition=inline;%20filename=")
      assert_equal "response-headers", tempfile.original_filename

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Disposition=inline;%20filename=\"\"")
      assert_equal "response-headers", tempfile.original_filename

      tempfile = Down::NetHttp.download("#{$httpbin}/")
      assert_nil tempfile.original_filename

      tempfile = Down::NetHttp.download("#{$httpbin}")
      assert_nil tempfile.original_filename
    end

    it "adds #content_type extracted from Content-Type" do
      tempfile = Down::NetHttp.download("#{$httpbin}/image/png")
      assert_equal "image/png", tempfile.content_type

      tempfile = Down::NetHttp.download("#{$httpbin}/encoding/utf8")
      assert_equal "text/html; charset=utf-8", tempfile.headers["Content-Type"]
      assert_equal "text/html", tempfile.content_type

      tempfile = Down::NetHttp.download("#{$httpbin}/response-headers?Content-Type=Text/Plain")
      assert_equal "text/plain", tempfile.content_type

      tempfile.headers.delete("Content-Type")
      assert_nil tempfile.content_type

      tempfile.headers["Content-Type"] = ""
      assert_nil tempfile.content_type
    end

    it "accepts download destination" do
      tempfile = Tempfile.new("destination")
      result = Down::NetHttp.download("#{$httpbin}/bytes/#{20*1024}?seed=0", destination: tempfile.path)
      assert_equal HTTP.get("#{$httpbin}/bytes/#{20*1024}?seed=0").to_s, File.binread(tempfile.path)
      assert_nil result
    end

    it "raises on HTTP error responses" do
      error = assert_raises(Down::NotFound) { Down::NetHttp.download("#{$httpbin}/status/404") }
      assert_equal "404 Not Found", error.message
      assert_kind_of Net::HTTPResponse, error.response

      error = assert_raises(Down::ClientError) { Down::NetHttp.download("#{$httpbin}/status/403") }
      assert_equal "403 Forbidden", error.message
      assert_kind_of Net::HTTPResponse, error.response

      error = assert_raises(Down::ServerError) { Down::NetHttp.download("#{$httpbin}/status/500") }
      assert_equal "500 Internal Server Error", error.message
      assert_kind_of Net::HTTPResponse, error.response

      error = assert_raises(Down::ServerError) { Down::NetHttp.download("#{$httpbin}/status/599") }
      assert_equal "599 Custom", error.message
      assert_kind_of Net::HTTPResponse, error.response

      error = assert_raises(Down::ResponseError) { Down::NetHttp.download("#{$httpbin}/status/999") }
      assert_equal "999 Custom", error.message
      assert_kind_of Net::HTTPResponse, error.response
    end

    it "raises on not modified" do
      error = assert_raises(Down::NotModified) { Down::NetHttp.download("#{$httpbin}/status/304") }
      assert_equal "304 Not Modified", error.message
      assert_kind_of Net::HTTPNotModified, error.response
    end

    it "closes the connection on HTTP error responses" do
      Net::HTTP.any_instance.expects(:do_finish).times(2)

      assert_raises(Down::NotFound) { Down::NetHttp.download("#{$httpbin}/status/404") }
      assert_raises(Down::NotModified) { Down::NetHttp.download("#{$httpbin}/status/304") }
    end

    it "closes the connection when download fails" do
      Down::ChunkedIO.any_instance.expects(:close).once

      assert_raises(Down::TooLarge) { Down::NetHttp.download("#{$httpbin}/stream-bytes/100", max_size: 50) }
    end

    it "doesn't convert exceptions raised by given procs" do
      assert_raises(IOError) do
        Down::NetHttp.download("#{$httpbin}/bytes/100", progress_proc: -> (*) { raise IOError })
      end

      assert_raises(Errno::ENOSPC) do
        Down::NetHttp.download("#{$httpbin}/bytes/100", content_length_proc: -> (*) { raise Errno::ENOSPC })
      end
    end

    it "follows redirects with any status" do
      [300, 301, 302, 303, 307, 308].each do |status|
        tempfile = Down::NetHttp.download("#{$httpbin}/redirect-to?status_code=#{status}&url=#{CGI.escape("#{$httpbin}/get")}")
        assert_equal "#{$httpbin}/get", tempfile.url
      end
    end

    it "doesn't follow 305 Use Proxy responses" do
      error = assert_raises(Down::ResponseError) { Down::NetHttp.download("#{$httpbin}/redirect-to?status_code=305&url=#{CGI.escape("#{$httpbin}/get")}") }
      assert_equal "305 Use Proxy", error.message
    end

    it "raises response error on redirects without location" do
      error = assert_raises(Down::ResponseError) { Down::NetHttp.download("#{$httpbin}/status/302") }
      assert_equal "302 Found", error.message
      assert_kind_of Net::HTTPRedirection, error.response
    end

    it "accepts non-escaped URLs" do
      tempfile = Down::NetHttp.download("#{$httpbin}/etag/foo bar")
      assert_equal "foo bar", tempfile.headers["Etag"]
    end

    it "only normalizes URLs when URI says the URL is invalid" do
      url = "#{$httpbin}/etag/2ELk8hUpTC2wqJ%2BZ%25GfTFA.jpg"
      tempfile = Down::NetHttp.download(url)
      assert_equal url, tempfile.url
    end

    it "accepts :uri_normalizer" do
      assert_raises(Down::InvalidUrl) do
        Down::NetHttp.download("#{$httpbin}/etag/foo bar", uri_normalizer: -> (uri) { uri })
      end
    end

    it "raises on invalid URLs" do
      assert_raises(Down::InvalidUrl) { Down::NetHttp.download("foo://example.org") }
      assert_raises(Down::InvalidUrl) { Down::NetHttp.download("| ls") }
    end

    it "raises on invalid redirect url" do
      error = assert_raises(Down::ResponseError) { Down::NetHttp.download("#{$httpbin}/redirect-to?url=#{CGI.escape("ftp://localhost/file.txt")}") }
      assert_equal "Invalid Redirect URI: ftp://localhost/file.txt", error.message
      assert_kind_of Net::HTTPRedirection, error.response

      error = assert_raises(Down::ResponseError) { Down::NetHttp.download("#{$httpbin}/redirect-to?url=#{CGI.escape("http://exa mple.com")}") }
      assert_equal "Invalid Redirect URI: http://exa mple.com", error.message
      assert_kind_of Net::HTTPRedirection, error.response
    end

    it "raises on connection errors" do
      assert_raises(Down::ConnectionError) { Down::NetHttp.download("http://localhost:9999") }
    end

    it "raises on timeout errors" do
      assert_raises(Down::TimeoutError) { Down::NetHttp.download("#{$httpbin}/delay/0.5", read_timeout: 0, open_timeout: 0) }
    end

    it "doesn't trip up on unknown response status" do
      assert_raises(Down::ClientError) { Down::NetHttp.download("#{$httpbin}/status/444") }
    end
  end

  describe "#open" do
    it "streams response body in chunks" do
      io = Down::NetHttp.open("#{$httpbin}/stream/10")
      assert_equal 10, io.each_chunk.count
    end

    it "accepts an URI object" do
      io = Down::NetHttp.open(URI("#{$httpbin}/stream/10"))
      assert_equal 10, io.each_chunk.count
    end

    it "downloads on demand" do
      start = Time.now
      io = Down::NetHttp.open("#{$httpbin}/drip?duration=0.5&delay=0")
      io.close
      assert_operator Time.now - start, :<, 0.5
    end

    it "follows redirects" do
      io = Down::NetHttp.open("#{$httpbin}/redirect/1")
      assert_equal "#{$httpbin}/get", JSON.parse(io.read)["url"]
      io = Down::NetHttp.open("#{$httpbin}/redirect/2")
      assert_equal "#{$httpbin}/get", JSON.parse(io.read)["url"]
      assert_raises(Down::TooManyRedirects) { Down::NetHttp.open("#{$httpbin}/redirect/3") }

      io = Down::NetHttp.open("#{$httpbin}/redirect/3", max_redirects: 3)
      assert_equal "#{$httpbin}/get", JSON.parse(io.read)["url"]
      assert_raises(Down::TooManyRedirects) { Down::NetHttp.open("#{$httpbin}/redirect/4", max_redirects: 3) }

      io = Down::NetHttp.open("#{$httpbin}/absolute-redirect/1")
      assert_equal "#{$httpbin}/get", JSON.parse(io.read)["url"]
      io = Down::NetHttp.open("#{$httpbin}/relative-redirect/1")
      assert_equal "#{$httpbin}/get", JSON.parse(io.read)["url"]
    end

    it "doesn't follow 305 Use Proxy responses" do
      error = assert_raises(Down::ResponseError) { Down::NetHttp.open("#{$httpbin}/redirect-to?status_code=305&url=#{CGI.escape("#{$httpbin}/get")}") }
      assert_equal "305 Use Proxy", error.message
    end

    it "removes Authorization header on  redirects" do
      io = Down::NetHttp.open("#{$httpbin}/redirect/1", headers: {"Authorization" => "Basic dXNlcjpwYXNzd29yZA=="})
      assert_nil JSON.parse(io.read)["headers"]["Authorization"]
    end

    it "removes Authorization header on redirects regardless of name case or type" do
      [{ "authorization" => "Bearer secret" }, { "AUTHORIZATION" => "Bearer secret" }, { authorization: "Bearer secret" }, { "Authorization": "Bearer secret" }].each do |headers|
        response = Down::NetHttp.open("#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}", headers: headers)
        assert_nil JSON.parse(response.read)["headers"]["Authorization"]
      end
    end

    it "removes Cookie header on cross-origin redirects regardless of name case or type" do
      [{ "COOKIE" => "user=value" }, { cookie: "user=value" }, { "Cookie": "user=value" }].each do |headers|
        response = Down::NetHttp.open("#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}", headers: headers)
        assert_nil JSON.parse(response.read)["headers"]["Cookie"]
      end
    end

    it "removes Proxy-Authorization header on cross-origin redirects" do
      [{ "Proxy-Authorization" => "Basic secret" }, { "proxy-authorization": "Basic secret" }].each do |headers|
        response = Down::NetHttp.open("#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}", headers: headers)
        assert_nil JSON.parse(response.read)["headers"]["Proxy-Authorization"]
      end
    end

    it "removes Basic Auth credentials header on absolute redirects" do
      io = Down::NetHttp.open("#{$httpbin.sub("http://", '\0user:password@')}/absolute-redirect/1", )
      assert_nil JSON.parse(io.read)["headers"]["Authorization"]
    end

    it "preserves Basic Auth credentials header on relative redirects" do
      io = Down::NetHttp.open("#{$httpbin.sub("http://", '\0user:password@')}/relative-redirect/1", )
      assert_equal "Basic dXNlcjpwYXNzd29yZA==", JSON.parse(io.read)["headers"]["Authorization"]
    end

    it "preserves Cookie header on same-origin redirects" do
      io = Down::NetHttp.open("#{$httpbin}/redirect/1", headers: { "Cookie" => "user=value" })
      assert_equal "user=value", JSON.parse(io.read)["headers"]["Cookie"]
    end

    it "forwards cookies on same-origin redirects without attributes" do
      io = Down::NetHttp.open("#{$httpbin}/cookies/set?foo=bar&baz=quux", headers: { "Cookie" => "user=value; foo=old" })
      assert_equal "user=value; foo=bar; baz=quux", JSON.parse(io.read)["headers"]["Cookie"]
    end

    it "doesn't forward cookies on cross-origin redirects" do
      io = Down::NetHttp.open("#{$httpbin}/cookies/set?session=injected&admin=true&url=#{CGI.escape(cross_origin_url)}")
      assert_nil JSON.parse(io.read)["headers"]["Cookie"]
    end

    it "doesn't forward cookies collected on same-origin redirects to other origins" do
      target = "#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}"
      io = Down::NetHttp.open("#{$httpbin}/cookies/set?session=injected&url=#{CGI.escape(target)}", headers: { "Cookie" => "user=value" }, auth_on_redirect: true)
      assert_equal "user=value", JSON.parse(io.read)["headers"]["Cookie"]
    end

    it "removes Cookie header on cross-origin redirects" do
      io = Down::NetHttp.open("#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}", headers: { "Cookie" => "user=value" })
      assert_nil JSON.parse(io.read)["headers"]["Cookie"]
    end

    it "preserves Cookie header on cross-origin redirects, when asked" do
      io = Down::NetHttp.open("#{$httpbin}/redirect-to?url=#{CGI.escape(cross_origin_url)}", headers: { "Cookie" => "user=value" }, auth_on_redirect: true)
      assert_equal "user=value", JSON.parse(io.read)["headers"]["Cookie"]
    end

    it "preserves Authorization header on redirect, when asked" do
      io = Down::NetHttp.open("#{$httpbin.sub("http://", '\0user:password@')}/redirect/1", auth_on_redirect:true )
      assert_equal "Basic dXNlcjpwYXNzd29yZA==", JSON.parse(io.read)["headers"]["Authorization"]
    end

    it "returns content in encoding specified by charset" do
      io = Down::NetHttp.open("#{$httpbin}/stream/10")
      assert_equal Encoding::BINARY, io.read.encoding

      io = Down::NetHttp.open("#{$httpbin}/get")
      assert_equal Encoding::BINARY, io.read.encoding

      io = Down::NetHttp.open("#{$httpbin}/encoding/utf8")
      assert_equal Encoding::UTF_8, io.read.encoding
    end

    it "uses a default User-Agent" do
      io = Down::NetHttp.open("#{$httpbin}/user-agent")
      assert_equal "Down/#{Down::VERSION}", JSON.parse(io.read)["user-agent"]
    end

    it "doesn't have to be rewindable" do
      io = Down::NetHttp.open("#{$httpbin}/stream/10", rewindable: false)
      io.read
      assert_raises(IOError) { io.rewind }
    end

    it "extracts size from Content-Length" do
      io = Down::NetHttp.open(URI("#{$httpbin}/bytes/100"))
      assert_equal 100, io.size

      io = Down::NetHttp.open(URI("#{$httpbin}/stream-bytes/100"))
      assert_nil io.size
    end

    it "doesn't report Content-Length as size when Net::HTTP decodes the body" do
      %w[gzip x-gzip deflate GZIP].each do |encoding|
        io = Down::NetHttp.open("#{$httpbin}/encoded-bytes/#{encoding}/1000")
        assert_nil io.size
        assert_nil io.length
        assert_equal "a" * 1000, io.read
      end

      io = Down::NetHttp.open("#{$httpbin}/encoded-bytes/gzip/0")
      assert_nil io.size
      assert_equal "", io.read
    end

    it "reports Content-Length as size when Net::HTTP doesn't decode the body" do
      # Net::HTTP doesn't decode when the user sets Accept-Encoding or Range
      [{ "Accept-Encoding" => "identity" }, { "Range" => "bytes=0-" }].each do |headers|
        io = Down::NetHttp.open("#{$httpbin}/encoded-bytes/gzip/1000", headers:)
        refute_nil io.size
        assert_equal io.size, io.read.bytesize
        io.rewind
        assert_equal "a" * 1000, Zlib.gunzip(io.read)
      end

      # Net::HTTP doesn't decode partial content
      io = Down::NetHttp.open("#{$httpbin}/encoded-bytes/gzip/1000?content_range=1")
      refute_nil io.size
      assert_equal io.size, io.read.bytesize
      io.rewind
      assert_equal "a" * 1000, Zlib.gunzip(io.read)

      # Net::HTTP doesn't decode other encodings
      %w[identity none br UTF-8].each do |encoding|
        io = Down::NetHttp.open("#{$httpbin}/encoded-bytes/#{encoding}/1000")
        assert_equal 1000, io.size
        assert_equal "a" * 1000, io.read
      end

      # an empty body stays empty after decoding
      with_raw_server("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nContent-Encoding: gzip\r\nConnection: close\r\n\r\n") do |url|
        io = Down::NetHttp.open(url)
        assert_equal 0, io.size
        assert_equal "", io.read
      end
    end

    it "doesn't report Content-Length as size when a Transfer-Encoding is present" do
      [
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: identity\r\nConnection: close\r\n\r\nhello",
      ].each do |response|
        with_raw_server(response) do |url|
          io = Down::NetHttp.open(url)
          assert_nil io.size
          # net-http 0.9 frames a non-chunked Transfer-Encoding by Content-Length
          assert_includes ["hello", "hel"], io.read
        end
      end
    end

    it "closes the connection on #close" do
      io = Down::NetHttp.open("#{$httpbin}/bytes/100")
      Net::HTTP.any_instance.expects(:do_finish)
      io.close
    end

    it "accepts request headers" do
      io = Down::NetHttp.open("#{$httpbin}/headers", headers: { "Key" => "Value" })
      assert_equal "Value", JSON.parse(io.read)["headers"]["Key"]
    end

    it "respects user-supplied Accept-Encoding header" do
      io = Down::NetHttp.open("#{$httpbin}/headers", headers: { "Accept-Encoding" => "identity" })
      assert_equal "identity", JSON.parse(io.read)["headers"]["Accept-Encoding"]
    end

    # I don't know how to test that the proxy is actually used
    it "accepts proxy" do
      io = Down::NetHttp.open("#{$httpbin}/bytes/100", proxy: $httpbin)
      assert_equal 100, io.size

      io = Down::NetHttp.open("#{$httpbin}/bytes/100", proxy: $httpbin.sub("http://", '\0user:password@'))
      assert_equal 100, io.size

      io = Down::NetHttp.open("#{$httpbin}/bytes/100", proxy: URI($httpbin.sub("http://", '\0user:password@')))
      assert_equal 100, io.size
    end

    it "accepts :http_basic_authentication_option" do
      io = Down::NetHttp.open("#{$httpbin}/basic-auth/user/password", http_basic_authentication: ["user", "password"])
      assert_equal true, JSON.parse(io.read)["authenticated"]
    end

    it "detects and applies basic authentication from URL" do
      io = Down::NetHttp.open("#{$httpbin.sub("http://", '\0user:password@')}/basic-auth/user/password")
      assert_equal true, JSON.parse(io.read)["authenticated"]
    end

    it "applies default options" do
      net_http = Down::NetHttp.new(headers: { "User-Agent" => "Janko" })
      io = net_http.open("#{$httpbin}/user-agent")
      assert_equal "Janko", JSON.parse(io.read)["user-agent"]
    end

    it "saves response data" do
      io = Down::NetHttp.open("#{$httpbin}/response-headers?Key=Value&bar=baz")
      assert_equal "Value",             io.data[:headers]["Key"]
      assert_equal "baz",               io.data[:headers]["Bar"]
      assert_equal 200,                 io.data[:status]
      assert_kind_of Net::HTTPResponse, io.data[:response]
    end

    # The response URI is only available if a URI was used to create the request.
    # https://ruby-doc.org/stdlib-2.7.0/libdoc/net/http/rdoc/Net/HTTPResponse.html#uri
    it "constructs http response with #uri attribute set" do
      io = Down::NetHttp.open("#{$httpbin}/get")
      assert_equal URI("#{$httpbin}/get"), io.data[:response].uri

      io = Down::NetHttp.open("#{$httpbin}/redirect/1")
      assert_equal URI("#{$httpbin}/get"), io.data[:response].uri # redirected uri
    end

    it "raises on HTTP error responses" do
      error = assert_raises(Down::ClientError) { Down::NetHttp.open("#{$httpbin}/status/404") }
      assert_equal "404 Not Found", error.message
      assert_kind_of Net::HTTPResponse, error.response

      error = assert_raises(Down::ServerError) { Down::NetHttp.open("#{$httpbin}/status/500") }
      assert_equal "500 Internal Server Error", error.message
      assert_kind_of Net::HTTPResponse, error.response
    end

    it "accepts non-escaped URLs" do
      io = Down::NetHttp.open("#{$httpbin}/etag/foo bar")
      assert_equal "foo bar", io.data[:headers]["Etag"]
    end

    it "accepts :uri_normalizer" do
      assert_raises(Down::InvalidUrl) do
        Down::NetHttp.open("#{$httpbin}/etag/foo bar", uri_normalizer: -> (uri) { uri })
      end
    end

    it "raises on invalid URLs" do
      assert_raises(Down::InvalidUrl) { Down::NetHttp.open("foo://example.org") }
    end

    it "raises on invalid redirect url" do
      error = assert_raises(Down::ResponseError) { Down::NetHttp.open("#{$httpbin}/redirect-to?url=#{CGI.escape("ftp://localhost/file.txt")}") }
      assert_equal "Invalid Redirect URI: ftp://localhost/file.txt", error.message
      assert_kind_of Net::HTTPRedirection, error.response
    end

    it "raises on #download options" do
      assert_raises(ArgumentError) { Down::NetHttp.open("#{$httpbin}/bytes/100", max_size: 5) }
    end

    it "ignores #download options the backend was initialized with" do
      net_http = Down::NetHttp.new(max_size: 5, extension: "txt")
      io = net_http.open("#{$httpbin}/bytes/100")
      assert_equal 100, io.size
    end

    it "closes the connection on HTTP error responses" do
      Net::HTTP.any_instance.expects(:do_finish).times(2)

      assert_raises(Down::NotFound) { Down::NetHttp.open("#{$httpbin}/status/404") }
      assert_raises(Down::NotModified) { Down::NetHttp.open("#{$httpbin}/status/304") }
    end

    it "raises on not modified" do
      error = assert_raises(Down::NotModified) { Down::NetHttp.open("#{$httpbin}/status/304") }
      assert_equal "304 Not Modified", error.message
      assert_kind_of Net::HTTPNotModified, error.response
    end

    it "raises on connection errors" do
      assert_raises(Down::ConnectionError) { Down::NetHttp.open("http://localhost:9999") }
    end

    it "raises on timeout errors" do
      assert_raises(Down::TimeoutError) { Down::NetHttp.open("#{$httpbin}/delay/0.5", read_timeout: 0).read }
    end

    it "re-raises SSL errors" do
      if defined?(Net::HTTP::VERSION) && Net::HTTP::VERSION.start_with?("0.2")
        Socket.expects(:tcp).raises(OpenSSL::SSL::SSLError)
      else
        TCPSocket.expects(:open).raises(OpenSSL::SSL::SSLError)
      end

      assert_raises(Down::SSLError) { Down::NetHttp.open($httpbin) }
    end

    it "re-raises other exceptions" do
      if defined?(Net::HTTP::VERSION) && Net::HTTP::VERSION.start_with?("0.2")
        Socket.expects(:tcp).raises(ArgumentError)
      else
        TCPSocket.expects(:open).raises(ArgumentError)
      end

      assert_raises(ArgumentError) { Down::NetHttp.open($httpbin) }
    end
  end

  %i[download open].each do |method|
    describe "##{method}" do
      it "raises on unknown options" do
        assert_raises(ArgumentError) { Down::NetHttp.send(method, "#{$httpbin}/get", foo: "bar") }
        assert_raises(ArgumentError) { Down::NetHttp.send(method, "#{$httpbin}/get", "User-Agent" => "Custom") }
      end

      it "raises connection error when body is shorter than Content-Length" do
        with_raw_server("HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\nabc") do |url|
          assert_raises(Down::ConnectionError) { Down::NetHttp.send(method, url).read }
        end
      end

      it "accepts IPv6 hosts" do
        begin
          TCPServer.new("::1", 0).close
        rescue SystemCallError, SocketError
          skip "IPv6 loopback is not available"
        end

        with_raw_server("HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc", host: "::1") do |url|
          assert_equal "abc", Down::NetHttp.send(method, url).read
        end
      end
    end

    describe "##{method} over TLS" do
      it "verifies the certificate with :ssl_ca_cert file" do
        with_tls_server do |url, cert_path|
          assert_equal "abc", Down::NetHttp.send(method, url, ssl_ca_cert: cert_path).read
        end
      end

      it "verifies the certificate with :ssl_ca_cert directory" do
        # jruby-openssl doesn't find certificates in a directory added with
        # OpenSSL::X509::Store#add_path when verifying the TLS connection
        skip "certificate directories aren't supported on JRuby" if RUBY_ENGINE == "jruby"

        with_tls_server do |url, cert_path|
          assert_equal "abc", Down::NetHttp.send(method, url, ssl_ca_cert: File.dirname(cert_path)).read
          assert_equal "abc", Down::NetHttp.send(method, url, ssl_ca_cert: [File.dirname(cert_path)]).read
        end
      end

      it "raises SSL error when the certificate isn't trusted" do
        with_tls_server do |url, _|
          assert_raises(Down::SSLError) { Down::NetHttp.send(method, url) }
        end
      end

      it "raises SSL error when the certificate isn't valid for the host" do
        with_tls_server do |url, cert_path|
          assert_raises(Down::SSLError) do
            Down::NetHttp.send(method, url.sub("localhost", "127.0.0.1"), ssl_ca_cert: cert_path)
          end
        end
      end

      it "accepts :ssl_verify_mode" do
        with_tls_server do |url, _|
          assert_equal "abc", Down::NetHttp.send(method, url, ssl_verify_mode: OpenSSL::SSL::VERIFY_NONE).read
        end
      end

      it "accepts :ssl_min_version and :ssl_max_version" do
        with_tls_server(max_version: :TLS1_2) do |url, cert_path|
          assert_equal "abc", Down::NetHttp.send(method, url, ssl_ca_cert: cert_path, ssl_max_version: :TLS1_2).read

          assert_raises(Down::SSLError) do
            Down::NetHttp.send(method, url, ssl_ca_cert: cert_path, ssl_min_version: :TLS1_3)
          end
        end
      end

      it "verifies the certificate against the host when connecting to a checked address" do
        Down::Utils.stubs(:public_address?).returns(true)

        with_tls_server do |url, cert_path|
          assert_equal "abc", Down::NetHttp.send(method, url, ssl_ca_cert: cert_path, allow_private: false).read

          Addrinfo.stubs(:getaddrinfo).returns([Addrinfo.tcp("127.0.0.1", 0)])

          assert_raises(Down::SSLError) do
            Down::NetHttp.send(method, url.sub("localhost", "example.invalid"), ssl_ca_cert: cert_path, allow_private: false)
          end
        end
      end
    end

    describe "##{method} without :allow_private" do
      before do
        @port = URI($httpbin).port
      end

      it "refuses non-public addresses" do
        [
          "#{$httpbin}/get",
          "http://127.0.0.1:#{@port}/get",
          "http://2130706433:#{@port}/get", # decimal form of 127.0.0.1
          "http://0.0.0.0:#{@port}/get",
          "http://[::1]:#{@port}/get",
          "http://[::ffff:127.0.0.1]:#{@port}/get",
          "http://10.0.0.1/",
          "http://172.16.0.1/",
          "http://192.168.0.1/",
          "http://169.254.169.254/latest/meta-data/",
          "http://[fd00::1]/",
          "http://[fe80::1]/",
        ].each do |url|
          error = assert_raises(Down::ForbiddenAddress, url) { Down::NetHttp.send(method, url, allow_private: false) }
          assert_equal "#{URI(url).hostname} doesn't resolve to a public IP address", error.message
        end
      end

      it "refuses redirects to non-public addresses" do
        # allow only the initial request
        Down::Utils.stubs(:public_address?).returns(true).then.returns(false)

        assert_raises(Down::ForbiddenAddress) do
          Down::NetHttp.send(method, "http://127.0.0.1:#{@port}/redirect/1", allow_private: false)
        end
      end

      it "connects to the address that was checked" do
        Addrinfo.stubs(:getaddrinfo).returns([Addrinfo.tcp("10.0.0.1", 0), Addrinfo.tcp("127.0.0.1", 0)])
        Down::Utils.stubs(:public_address?).with("10.0.0.1").returns(false)
        Down::Utils.stubs(:public_address?).with("127.0.0.1").returns(true)

        # host doesn't exist, so the request succeeds only if we connect to the resolved address
        io = Down::NetHttp.send(method, "http://example.invalid:#{@port}/relative-redirect/1", allow_private: false)
        assert_equal "http://example.invalid:#{@port}/get", JSON.parse(io.read)["url"]
      end

      it "tries the next address when one cannot be reached" do
        # 192.0.2.1 is reserved for documentation, so nothing listens there
        Addrinfo.stubs(:getaddrinfo).returns([Addrinfo.tcp("192.0.2.1", 0), Addrinfo.tcp("127.0.0.1", 0)])
        Down::Utils.stubs(:public_address?).returns(true)

        io = Down::NetHttp.send(method, "http://example.invalid:#{@port}/get", allow_private: false, open_timeout: 0.2)
        assert_equal "http://example.invalid:#{@port}/get", JSON.parse(io.read)["url"]

        Addrinfo.stubs(:getaddrinfo).returns([Addrinfo.tcp("192.0.2.1", 0)])

        assert_raises(Down::ConnectionError) do
          Down::NetHttp.send(method, "http://example.invalid:#{@port}/get", allow_private: false, open_timeout: 0.2)
        end
      end

      it "is not supported with a proxy" do
        assert_raises(ArgumentError) { Down::NetHttp.send(method, "#{$httpbin}/get", allow_private: false, proxy: $httpbin) }
        assert_raises(ArgumentError) { Down::NetHttp.send(method, "#{$httpbin}/get", allow_private: false, proxy: URI($httpbin)) }
        assert_raises(ArgumentError) { Down::NetHttp.new(proxy: $httpbin).send(method, "#{$httpbin}/get", allow_private: false) }
        assert_raises(ArgumentError) do
          Down::NetHttp.send(method, "#{$httpbin}/get", allow_private: false, proxy_http_basic_authentication: [$httpbin, "user", "password"])
        end
      end

      it "ignores proxy from environment variables" do
        # nothing listens on the proxy address, so the request succeeds only if the proxy isn't used
        ENV["http_proxy"] = "http://192.0.2.1:8080"
        Addrinfo.stubs(:getaddrinfo).returns([Addrinfo.tcp("127.0.0.1", 0)])
        Down::Utils.stubs(:public_address?).returns(true)

        io = Down::NetHttp.send(method, "http://example.invalid:#{@port}/get", allow_private: false, open_timeout: 0.5)
        assert_equal "http://example.invalid:#{@port}/get", JSON.parse(io.read)["url"]
      ensure
        ENV.delete("http_proxy")
      end

      it "raises timeout error when resolving the host takes too long" do
        Timeout.expects(:timeout).with(0.5, Down::TimeoutError, "timed out waiting for connection to open").raises(Down::TimeoutError)

        assert_raises(Down::TimeoutError) do
          Down::NetHttp.send(method, "http://example.com/", allow_private: false, open_timeout: 0.5)
        end
      end

      it "applies open timeout to all addresses together" do
        # nothing listens on these documentation addresses
        addresses = (1..5).map { |n| Addrinfo.tcp("192.0.2.#{n}", 0) }
        Addrinfo.stubs(:getaddrinfo).returns(addresses)
        Down::Utils.stubs(:public_address?).returns(true)

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        assert_raises(Down::ConnectionError) do
          Down::NetHttp.send(method, "http://example.invalid:#{@port}/get", allow_private: false, open_timeout: 0.3)
        end
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1
      end

      it "raises connection errors when host cannot be resolved" do
        assert_raises(Down::ConnectionError) { Down::NetHttp.send(method, "http://example.invalid/", allow_private: false) }
      end

      it "is allowed by default" do
        io = Down::NetHttp.send(method, "#{$httpbin}/get")
        assert_equal "#{$httpbin}/get", JSON.parse(io.read)["url"]

        io = Down::NetHttp.send(method, "#{$httpbin}/get", allow_private: true)
        assert_equal "#{$httpbin}/get", JSON.parse(io.read)["url"]
      end

      it "can be disabled by default" do
        net_http = Down::NetHttp.new(allow_private: false)
        assert_raises(Down::ForbiddenAddress) { net_http.send(method, "#{$httpbin}/get") }
      end
    end
  end

  describe "#forward_cookies" do
    it "ignores malformed cookies" do
      headers = { "Cookie" => "flag; a=1; ; =x" }

      Down::NetHttp.new.send(:forward_cookies, headers, ["b=2; Path=/", "novalue", "=noname; Path=/", " =blank"])

      assert_equal({ "Cookie" => "flag; a=1; b=2" }, headers)
    end
  end
end

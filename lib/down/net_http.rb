# frozen-string-literal: true

require "net/http"
require "openssl"
require "addressable/uri"

require "down/backend"

require "tempfile"

module Down
  # Provides streaming downloads implemented with Net::HTTP.
  class NetHttp < Backend
    # @rbs @options: Hash[Symbol, untyped]

    URI_NORMALIZER = -> (url) do
      addressable_uri = Addressable::URI.parse(url)
      addressable_uri.normalize.to_s
    end #: ^(String) -> String

    # Content encodings that Net::HTTP transparently decodes.
    DECODED_ENCODINGS = %w[gzip x-gzip deflate].freeze #: Array[String]
    private_constant :DECODED_ENCODINGS

    # Options that only #download accepts.
    DOWNLOAD_OPTIONS = %i[
      max_size progress_proc content_length_proc destination extension tempfile_name
    ].freeze #: Array[Symbol]
    private_constant :DOWNLOAD_OPTIONS

    DEFAULT_OPTIONS = {
      headers:        { "User-Agent" => "Down/#{Down::VERSION}" }.freeze,
      max_redirects:  2,
      open_timeout:   30,
      read_timeout:   30,
      uri_normalizer: URI_NORMALIZER,
    }.freeze #: Hash[Symbol, untyped]

    # Initializes the backend with common defaults.
    #: (**untyped options) -> void
    def initialize(...)
      @options = merge_options(DEFAULT_OPTIONS, ...)
    end

    # Downloads a remote file to disk using Net::HTTP. Accepts the same
    # request options as #open, and a few more.
    #: (url url, destination: String, ?max_size: Integer?, ?progress_proc: (^(Integer) -> void)?, ?content_length_proc: (^(Integer?) -> void)?, ?extension: String?, ?tempfile_name: String?, ?headers: Hash[String, String], ?max_redirects: Integer, ?auth_on_redirect: bool, ?allow_private: bool, ?proxy: (String | URI::Generic | bool)?, **untyped) -> nil
    #: (url url, ?destination: nil, ?max_size: Integer?, ?progress_proc: (^(Integer) -> void)?, ?content_length_proc: (^(Integer?) -> void)?, ?extension: String?, ?tempfile_name: String?, ?headers: Hash[String, String], ?max_redirects: Integer, ?auth_on_redirect: bool, ?allow_private: bool, ?proxy: (String | URI::Generic | bool)?, **untyped) -> downloaded_file
    def download(url, ...)
      options = merge_options(@options, ...)

      max_size            = options.delete(:max_size) #: Integer?
      progress_proc       = options.delete(:progress_proc)
      content_length_proc = options.delete(:content_length_proc)
      destination         = options.delete(:destination)
      extension           = options.delete(:extension)
      tempfile_name       = options.delete(:tempfile_name)

      io = open(url, **options, rewindable: false)

      begin
        response = io.data[:response] #: Net::HTTPResponse
        uri      = response.uri #: URI::Generic

        # Raise an exception early if the file is too large.
        content_length = response["Content-Length"]&.to_i
        too_large!(content_length, max_size) if content_length && max_size && content_length > max_size
        content_length_proc&.call(content_length)

        extname  = extension ? ".#{extension}" : File.extname(uri.path.to_s)
        tempfile = Tempfile.new([tempfile_name || "down-net_http", extname], binmode: true)

        io.each_chunk do |chunk|
          tempfile.write(chunk)

          too_large!(tempfile.size, max_size) if max_size && tempfile.size > max_size
          progress_proc&.call(tempfile.size)
        end

        tempfile.open # flush written content

        tempfile = tempfile.extend(Down::NetHttp::DownloadedFile) #: Tempfile & Down::NetHttp::DownloadedFile
        tempfile.url     = uri.to_s
        tempfile.headers = normalize_headers(response.each_header)
        # for the deprecated OpenURI::Meta methods
        tempfile.instance_variable_set(:@status, [response.code, response.message])
        tempfile.instance_variable_set(:@metas, response.each_name.to_h { |name| [name, response.get_fields(name)] })

        # read content in the encoding specified by the charset
        tempfile.set_encoding(find_encoding(tempfile.charset) || Encoding::BINARY)

        download_result(tempfile, destination) #: downloaded_file?
      rescue
        tempfile&.close!
        raise
      ensure
        io.close # close HTTP connection
      end
    end

    # Starts retrieving the remote file using Net::HTTP and returns an IO-like
    # object which downloads the response body on-demand.
    #: (url url, ?rewindable: bool, ?headers: Hash[String, String], ?max_redirects: Integer, ?auth_on_redirect: bool, ?allow_private: bool, ?proxy: (String | URI::Generic | bool)?, **untyped) -> ChunkedIO
    def open(url, ...)
      # #download options the backend was initialized with don't apply here
      options = merge_options(@options.except(*DOWNLOAD_OPTIONS), ...)

      uri_normalizer = options.delete(:uri_normalizer)
      rewindable     = options.delete(:rewindable) { true }

      uri = ensure_uri(normalize_uri(url, uri_normalizer:))

      # Create a Fiber that halts when response headers are received.
      request = Fiber.new do
        # :max_redirects comes from DEFAULT_OPTIONS
        net_http_request(uri, **options) do |response| # steep:ignore
          Fiber.yield response
        end
      end

      response = request.resume

      unless response.is_a?(Net::HTTPSuccess)
        request.resume # close HTTP connection
        response_error!(response)
      end

      # Build an IO-like object that will retrieve response body on-demand.
      Down::ChunkedIO.new(
        chunks:     enum_for(:stream_body, response),
        size:       content_length(response),
        encoding:   response.type_params["charset"],
        rewindable: rewindable,
        on_close:   -> { request.resume }, # close HTTP connnection
        data: {
          status:   response.code.to_i,
          headers:  normalize_headers(response.each_header),
          response: response,
        },
      )
    end

    private

    # Makes a Net::HTTP request and follows redirects. Yields the final
    # response before its body is read, which can also be a non-successful one.
    #: (URI::Generic uri, max_redirects: Integer, ?auth_on_redirect: bool, **untyped options) { (Net::HTTPResponse) -> void } -> void
    def net_http_request(uri, max_redirects:, auth_on_redirect: false, **options, &block)
      headers = options[:headers] = (options[:headers] || {}).dup

      # remember cookies provided by the caller, so that we can tell them apart
      # from cookies collected from redirect responses
      user_cookie = cookie_header(headers)

      loop do
        # keep credentials out of the URL, so that redirects don't inherit them
        if uri.user || uri.password
          options[:http_basic_authentication] ||= [uri.user, uri.password]
          uri = uri.dup
          uri.user = nil
          uri.password = nil
        end

        response = net_http_response(uri, **options, &block)

        return unless redirect?(response)

        raise Down::TooManyRedirects, "too many redirects" if max_redirects == 0

        # fail if redirect URI is not a valid http or https URL
        begin
          location = ensure_uri(response["Location"], allow_relative: true)
        rescue Down::InvalidUrl
          raise ResponseError.new("Invalid Redirect URI: #{response["Location"]}", response)
        end

        relative = location.relative?
        location = uri + location if relative
        same_origin = same_origin?(uri, location)

        # do not leak credentials on redirect
        unless auth_on_redirect
          delete_header(headers, "Authorization")
          delete_header(headers, "Proxy-Authorization") unless same_origin
          # basic authentication is kept only when the server redirects to a
          # relative location on the same origin
          options.delete(:http_basic_authentication) unless relative && same_origin
        end

        if same_origin
          # forward cookies set by the redirect response
          forward_cookies(headers, response.get_fields("Set-Cookie"))
        else
          # cookies set by the redirect response are scoped to its origin, so
          # we never send them to another origin, and caller's cookies are
          # treated as credentials
          set_cookie_header(headers, auth_on_redirect ? user_cookie : nil)
        end

        uri = location
        max_redirects -= 1
      end
    end

    # Makes a single Net::HTTP request. Yields the response before its body is
    # read, unless it's a redirect that should be followed.
    #: (URI::Generic uri, ?allow_private: bool, **untyped options) { (Net::HTTPResponse) -> void } -> Net::HTTPResponse
    def net_http_response(uri, allow_private: true, **options)
      unless allow_private
        # a proxy would be the one connecting to the host, so fail loudly
        # instead of making a request we cannot check
        if options[:proxy] || options[:proxy_http_basic_authentication]
          raise ArgumentError, "Down::NetHttp doesn't support disabling the :allow_private option when using a proxy"
        end

        options[:proxy] = false # don't use the proxy from environment variables
      end

      http, request = create_net_http(uri, **options)

      start_connection(http, allow_private:)

      begin
        http.request(request) do |response|
          response.uri = uri # not set for requests created from a path

          yield response unless redirect?(response)

          # Tell Net::HTTP not to read the rest of the body, as the caller may
          # have wanted only a portion of it. Redirect bodies are never read,
          # as they're not limited by :max_size, and Net::HTTP would otherwise
          # read and decompress them into memory in full. The connection is
          # closed afterwards, so it doesn't need to be drained.
          response.instance_variable_set("@read", true)
        end
      ensure
        http.finish
      end
    rescue => exception
      request_error!(exception)
    end

    # Opens the connection. When private addresses aren't allowed, we connect
    # to an address we've checked, so that the host cannot resolve to a
    # different one when connecting. If it cannot be reached, the next one is
    # tried, like Net::HTTP does when it resolves the host itself. The open
    # timeout applies to resolving the host and trying all of its addresses
    # together, as the host decides how many of them there are. The remaining
    # time is divided between addresses that are left, so that one unreachable
    # address doesn't use all of it.
    #: (Net::HTTP http, allow_private: bool) -> void
    def start_connection(http, allow_private:)
      if allow_private
        http.start
        return
      end

      open_timeout = http.open_timeout
      deadline     = monotonic_time + open_timeout if open_timeout

      addresses = Utils.public_addresses(http.address, timeout: open_timeout)

      addresses.each_with_index do |address, index|
        if deadline
          remaining = deadline - monotonic_time
          raise Net::OpenTimeout if remaining <= 0
          http.open_timeout = remaining / (addresses.size - index)
        end

        http.ipaddr = address
        http.start
        break
      rescue SystemCallError, Net::OpenTimeout
        raise if address == addresses.last
      ensure
        http.open_timeout = open_timeout
      end
    end

    #: () -> Float
    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Returns whether the response is a redirect that can be followed. The
    # Location of a 305 response is a proxy to repeat the request through,
    # which clients shouldn't follow for security reasons (RFC 9110).
    #: (Net::HTTPResponse response) -> bool
    def redirect?(response)
      response.is_a?(Net::HTTPRedirection) &&
        !response.is_a?(Net::HTTPNotModified) &&
        !response.is_a?(Net::HTTPUseProxy) &&
        !response["Location"].nil?
    end

    # Adds name/value pairs from the given Set-Cookie header values to the
    # Cookie request header, ignoring any cookie attributes.
    #: (Hash[Symbol | String, untyped] headers, Array[String]? set_cookies) -> void
    def forward_cookies(headers, set_cookies)
      return if set_cookies.nil? || set_cookies.empty?

      cookies = parse_cookie_header(cookie_header(headers))

      set_cookies.each do |set_cookie|
        name, value = set_cookie.split(";", 2).first.to_s.split("=", 2)
        next if name.nil? || value.nil? || name.strip.empty?

        cookies[name.strip] = value.strip
      end

      set_cookie_header(headers, cookies.map { |name, value| value ? "#{name}=#{value}" : name }.join("; "))
    end

    # Parses the Cookie request header value into a hash.
    #: (String? value) -> Hash[String, String?]
    def parse_cookie_header(value)
      cookies = {} #: Hash[String, String?]

      value.to_s.split(";").each do |pair|
        name, value = pair.split("=", 2).map(&:strip)
        cookies[name] = value unless name.nil? || name.empty?
      end

      cookies
    end

    # Returns the Cookie request header value from the given headers.
    #: (Hash[untyped, untyped] headers) -> String?
    def cookie_header(headers)
      headers.find { |name, _| cookie_header?(name) }&.last
    end

    # Sets the Cookie request header value in the given headers, removing it
    # if the value is nil or empty.
    #: (Hash[Symbol | String, untyped] headers, String? value) -> void
    def set_cookie_header(headers, value)
      delete_header(headers, "Cookie")
      headers["Cookie"] = value unless value.nil? || value.empty?
    end

    # Returns whether the given header name is the Cookie header.
    #: (untyped name) -> bool
    def cookie_header?(name)
      header_name?(name, "Cookie")
    end

    # Removes the given header from the headers, matching names the way
    # Net::HTTP does, case-insensitively and regardless of String or Symbol.
    #: (Hash[Symbol | String, untyped] headers, String name) -> void
    def delete_header(headers, name)
      headers.delete_if { |key, _| header_name?(key, name) }
    end

    # Returns whether the given header key refers to the given header name.
    #: (untyped key, String name) -> bool
    def header_name?(key, name)
      (key.is_a?(String) || key.is_a?(Symbol)) && key.to_s.casecmp?(name)
    end

    # Returns whether the given URIs have the same scheme, host and port.
    #: (URI::Generic uri, URI::Generic other_uri) -> bool
    def same_origin?(uri, other_uri)
      uri.scheme.to_s.casecmp?(other_uri.scheme.to_s) &&
        uri.host.to_s.casecmp?(other_uri.host.to_s) &&
        uri.port == other_uri.port
    end

    # Build a Net::HTTP object for making a request.
    #: (URI::Generic uri, ?proxy: (String | URI::Generic | bool)?, ?proxy_http_basic_authentication: [String | URI::Generic, String?, String?]?, ?ssl_verify_mode: Integer?, ?ssl_ca_cert: untyped, ?ssl_min_version: untyped, ?ssl_max_version: untyped, ?read_timeout: Numeric?, ?open_timeout: Numeric?, ?headers: Hash[String, String], ?http_basic_authentication: [String?, String?]?) -> [Net::HTTP, Net::HTTP::Get]
    def create_net_http(uri, proxy: nil, proxy_http_basic_authentication: nil, ssl_verify_mode: nil, ssl_ca_cert: nil, ssl_min_version: nil, ssl_max_version: nil, read_timeout: nil, open_timeout: nil, headers: {}, http_basic_authentication: nil)
      if proxy_http_basic_authentication
        proxy, proxy_user, proxy_password = proxy_http_basic_authentication
      end

      if proxy == false
        http = Net::HTTP.new(uri.hostname.to_s, uri.port, nil) # don't use the proxy from environment variables
      elsif proxy.is_a?(String) || proxy.is_a?(URI::Generic)
        proxy = URI(proxy)
        http_class = Net::HTTP::Proxy(proxy.hostname, proxy.port, proxy_user || proxy.user, proxy_password || proxy.password)
        http = http_class.new(uri.hostname.to_s, uri.port)
      else
        http = Net::HTTP.new(uri.hostname.to_s, uri.port)
      end

      # Handle SSL parameters.
      if uri.is_a?(URI::HTTPS)
        http.use_ssl = true
        http.verify_mode = ssl_verify_mode || OpenSSL::SSL::VERIFY_PEER
        http.min_version = ssl_min_version if ssl_min_version
        http.max_version = ssl_max_version if ssl_max_version
        store = OpenSSL::X509::Store.new
        if ssl_ca_cert
          Array(ssl_ca_cert).each do |cert|
            File.directory?(cert) ? store.add_path(cert) : store.add_file(cert)
          end
        else
          store.set_default_paths
        end
        http.cert_store = store
      end

      http.read_timeout = read_timeout
      http.open_timeout = open_timeout
      http.ignore_eof   = false # fail when the body is shorter than Content-Length

      # A path is passed instead of the URI, because for an IPv6 host
      # Net::HTTP before 0.8 fails to update the request URI from the Host
      # header. Net::HTTP then sets the Host header itself.
      http_uri = uri #: URI::HTTP
      get = Net::HTTP::Get.new(http_uri.request_uri, headers.to_h)

      user, password = http_basic_authentication || [uri.user, uri.password]
      get.basic_auth(user.to_s, password.to_s) if user || password

      [http, get]
    end

    # Yields chunks of the response body to the block.
    #: (Net::HTTPResponse response) { (String) -> void } -> void
    def stream_body(response, &)
      response.read_body(&)
    rescue => exception
      request_error!(exception)
    end

    # Returns the Content-Length, unless a Transfer-Encoding is present or
    # Net::HTTP will decode the body, in which case it doesn't reflect the
    # number of bytes read. Decoding conditions mirror Net::HTTPResponse#inflater.
    #: (Net::HTTPResponse response) -> Integer?
    def content_length(response)
      return if response["Transfer-Encoding"]

      length = response.content_length
      return length if length.nil? || length.zero?
      return if response.decode_content && !response["Content-Range"] &&
                DECODED_ENCODINGS.include?(response["Content-Encoding"]&.downcase)

      length
    end

    # Checks that the url is a valid URI and that its scheme is http or https.
    #: (untyped url) -> URI::HTTP
    #: (untyped url, allow_relative: bool) -> URI::Generic
    def ensure_uri(url, allow_relative: false)
      begin
        uri = URI(url)
      rescue URI::InvalidURIError => exception
        raise Down::InvalidUrl, exception.message
      end

      unless allow_relative && uri.relative?
        raise Down::InvalidUrl, "URL scheme needs to be http or https: #{uri}" unless uri.is_a?(URI::HTTP)
      end

      uri
    end

    # Makes sure that the URL is properly encoded.
    #: (url url, uri_normalizer: ^(untyped) -> String) -> (URI::Generic | String)
    def normalize_uri(url, uri_normalizer:)
      URI(url)
    rescue URI::InvalidURIError
      uri_normalizer.call(url)
    end

    # Raises non-sucessful response as a Down::ResponseError.
    #: (Net::HTTPResponse response) -> bot
    def response_error!(response)
      code    = response.code.to_i
      message = response.message.split(" ").map(&:capitalize).join(" ")

      error_message = "#{code} #{message}"

      case response.code.to_i
      when 304      then raise Down::NotModified.new(error_message, response)
      when 404      then raise Down::NotFound.new(error_message, response)
      when 400..499 then raise Down::ClientError.new(error_message, response)
      when 500..599 then raise Down::ServerError.new(error_message, response)
      else               raise Down::ResponseError.new(error_message, response)
      end
    end

    # Re-raise Net::HTTP exceptions as Down::Error exceptions.
    #: (Exception exception) -> bot
    def request_error!(exception)
      case exception
      when Net::OpenTimeout
        raise Down::TimeoutError, "timed out waiting for connection to open"
      when Net::ReadTimeout
        raise Down::TimeoutError, "timed out while reading data"
      when EOFError, IOError, SocketError, SystemCallError
        raise Down::ConnectionError, exception.message
      when OpenSSL::SSL::SSLError
        raise Down::SSLError, exception.message
      else
        raise exception
      end
    end

    # Merge default and ad-hoc options, merging nested headers.
    #: (Hash[Symbol, untyped] options, **untyped new_options) -> Hash[Symbol, untyped]
    def merge_options(options, **new_options)
      new_options[:headers] ||= {}

      options.merge(new_options) do |key, value1, value2|
        key == :headers ? value1.merge(value2) : value2
      end
    end

    # Returns the encoding with the given name, if it exists.
    #: (String? name) -> Encoding?
    def find_encoding(name)
      Encoding.find(name) if name
    rescue ArgumentError
      nil
    end

    # Defines some additional attributes for the returned Tempfile.
    module DownloadedFile
      attr_accessor :url #: String
      attr_accessor :headers #: Hash[String, String]

      #: () -> String?
      def original_filename
        Utils.filename_from_content_disposition(headers["Content-Disposition"]) ||
        Utils.filename_from_path(URI(url).path.to_s)
      end

      #: () -> String?
      def content_type
        content_type = headers["Content-Type"].to_s.split(";").first.to_s.strip.downcase
        content_type unless content_type.empty?
      end

      # Returns the charset from the Content-Type header, defaulting to UTF-8
      # for text types (RFC 6838, section 4.2.1).
      #: () -> String?
      def charset
        charset = headers["Content-Type"].to_s[/;\s*charset\s*=\s*"?([^";\s]+)/i, 1]&.downcase
        charset || ("utf-8" if content_type&.start_with?("text/"))
      end

      # The methods below were defined by OpenURI::Meta when #download was
      # implemented with open-uri, and are kept for backwards compatibility.

      # @rbs @status: [String, String]
      # @rbs @metas: Hash[String, Array[String]]

      # Deprecated, use #headers instead.
      #: () -> Hash[String, String]
      def meta
        deprecation_warning(:meta, "#headers")
        @metas.transform_values { |values| values.join(", ") }
      end

      # Deprecated, use #headers instead.
      #: () -> Hash[String, Array[String]]
      def metas
        deprecation_warning(:metas, "#headers")
        @metas.transform_values(&:dup)
      end

      # Deprecated, use #url instead.
      #: () -> URI::Generic
      def base_uri
        deprecation_warning(:base_uri, "#url")
        URI(url)
      end

      # Deprecated, #download only returns files for successful responses.
      #: () -> [String, String]
      def status
        deprecation_warning(:status)
        @status.dup
      end

      # Deprecated, use #headers instead.
      #: () -> Time?
      def last_modified
        deprecation_warning(:last_modified, "#headers")
        require "time"
        Time.httpdate(@metas["last-modified"].join(", ")) if @metas["last-modified"]
      end

      # Deprecated, use #headers instead.
      #: () -> Array[String]
      def content_encoding
        deprecation_warning(:content_encoding, "#headers")
        @metas["content-encoding"].to_a.join(",").split(",").map { |value| value.strip.downcase }.reject(&:empty?)
      end

      private

      #: (Symbol name, ?String? replacement) -> void
      def deprecation_warning(name, replacement = nil)
        message = "Down::NetHttp::DownloadedFile##{name} is deprecated and will be removed in Down 7.0"
        message += ", use #{replacement} instead" if replacement
        # Tempfile is a delegator, which would add a frame for a method_missing call
        ::Kernel.warn "#{message}.", uplevel: 2
      end
    end
  end
end

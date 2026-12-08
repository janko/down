# frozen-string-literal: true

require "uri"
require "tempfile"
require "httpx"

require "down/backend"

module Down
  # Provides streaming downloads implemented with HTTPX.
  class Httpx < Backend
    USER_AGENT = "Down/#{Down::VERSION}"

    # HTTPX's plugin-composed sessions and stream responses (which delegate via
    # method_missing) aren't expressible with its shipped RBS, so the client and
    # response objects are left untyped here.
    # @rbs @method: Symbol | String
    # @rbs @client: untyped

    BASIC_AUTH = HTTPX::VERSION >= "1.0.0" ? :basic_auth : :basic_authentication #: Symbol

    # Initializes the backend with common defaults.
    #: (?method: Symbol | String, ?headers: Hash[String | Symbol, String], **untyped options) ?{ (untyped) -> untyped } -> void
    def initialize(method: :get, headers: {}, **options, &block)
      @method = method
      @client = HTTPX
          .plugin(:follow_redirects, max_redirects: 2)
          .plugin(BASIC_AUTH)
          .plugin(:stream)
          .with(
            headers: { "user-agent": USER_AGENT }.merge(headers),
            timeout: { connect_timeout: 30, write_timeout: 30, read_timeout: 30 },
            **options
          )

      @client = block.call(@client) if block
    end

    # Downloads the remote file to disk. Accepts HTTPX options via a hash or a
    # block, and some additional options as well.
    #: (url url, destination: String, ?max_size: Integer?, ?progress_proc: (^(Integer) -> void)?, ?content_length_proc: (^(Integer) -> void)?, ?extension: String?, ?tempfile_name: String?, **untyped) ?{ (untyped) -> untyped } -> nil
    #: (url url, ?destination: nil, ?max_size: Integer?, ?progress_proc: (^(Integer) -> void)?, ?content_length_proc: (^(Integer) -> void)?, ?extension: String?, ?tempfile_name: String?, **untyped) ?{ (untyped) -> untyped } -> downloaded_file
    def download(url, max_size: nil, progress_proc: nil, content_length_proc: nil, destination: nil, extension: nil, tempfile_name: nil, **, &)
      response = request(url, **, &)

      if response.headers.key?("content-length")
        content_length = response.headers["content-length"].to_i

        content_length_proc&.call(content_length)

        if max_size && content_length > max_size
          response.close
          too_large!(content_length, max_size)
        end
      end

      extname  = extension ? ".#{extension}" : File.extname(response.uri.path)
      tempfile = Tempfile.new([tempfile_name || "down-http", extname], binmode: true)

      stream_body(response) do |chunk|
        tempfile.write(chunk)
        chunk.clear # deallocate string

        progress_proc&.call(tempfile.size)

        if max_size && tempfile.size > max_size
          too_large!(tempfile.size, max_size)
        end
      end

      tempfile.open # flush written content

      tempfile = tempfile.extend(DownloadedFile) #: Tempfile & DownloadedFile
      tempfile.url     = response.uri.to_s
      tempfile.headers = normalize_headers(response.headers.to_h)
      tempfile.content_type = response.content_type.mime_type
      tempfile.charset = response.body.encoding

      download_result(tempfile, destination) #: downloaded_file?
    rescue
      tempfile&.close!
      raise
    end

    # Starts retrieving the remote file and returns an IO-like object which
    # downloads the response body on-demand. Accepts HTTPX options via a hash
    # or a block.
    #: (url url, ?rewindable: bool, **untyped) ?{ (untyped) -> untyped } -> ChunkedIO
    def open(url, rewindable: true, **, &)
      response = request(url, stream: true, **, &)

      Down::ChunkedIO.new(
        chunks:     enum_for(:stream_body, response),
        size:       response.headers["content-length"]&.to_i,
        encoding:   response.body.encoding,
        rewindable: rewindable,
        data:       {
          status:   response.status,
          headers:  normalize_headers(response.headers.to_h),
          response: response
        },
      )
    end

    private

    # Yields chunks of the response body to the block.
    #: (untyped response) { (String) -> void } -> void
    def stream_body(response, &block)
      response.each do |chunk|
        next if (300..399).include?(response.status)

        block.call(chunk)
      end

      case response.status
      when 304      then response_error!(response)
      when 300..399 then raise Down::TooManyRedirects, "too many redirects"
      end
    rescue => exception
      request_error!(exception)
    end

    #: (url url, ?method: Symbol | String, **untyped) ?{ (untyped) -> untyped } -> untyped
    def request(url, method: @method, **, &)
      response = send_request(method, url, **, &)
      response.raise_for_status
      response_error!(response) if response.status == 304 || !(200..399).include?(response.status)
      response
    rescue HTTPX::HTTPError
      response_error!(response)
    rescue => error
      request_error!(error)
    end

    #: (Symbol | String method, url url, ?allow_private: bool, **untyped) ?{ (untyped) -> untyped } -> untyped
    def send_request(method, url, allow_private: true, **options, &block)
      uri = URI(url)
      client = @client
      client = client.plugin(:ssrf_filter) unless allow_private # refuses non-public IP addresses
      if uri.user || uri.password
        client = client.basic_auth(uri.user, uri.password)
        uri.user = uri.password = nil
      end
      client = block.call(client) if block

      # when a request goes through a proxy, the :ssrf_filter plugin checks
      # the address of the proxy instead of the host (HTTPX < 1.9.3) or skips
      # filtering altogether (HTTPX >= 1.9.3), since the proxy resolves the
      # host itself; the :proxy plugin also uses proxies from environment
      # variables, so fail loudly instead of making a request we cannot check
      if !allow_private && (options.key?(:proxy) || client.class.default_options.respond_to?(:proxy))
        raise ArgumentError, "Down::Httpx doesn't support disabling the :allow_private option when using a proxy"
      end

      client.request(method.to_s.upcase, uri, stream: true, **options) # named splat avoids a Steep 2.1 crash
    rescue => exception
      request_error!(exception)
    end

    # Raises non-sucessful response as a Down::ResponseError.
    #: (untyped response) -> bot
    def response_error!(response)
      message = response.status.to_s

      case response.status
      when 304      then raise Down::NotModified.new(message, response)
      when 404      then raise Down::NotFound.new(message, response)
      when 400..499 then raise Down::ClientError.new(message, response)
      when 500..599 then raise Down::ServerError.new(message, response)
      else               raise Down::ResponseError.new(message, response)
      end
    end

    # Re-raise HTTP.rb exceptions as Down::Error exceptions.
    #: (Exception exception) -> bot
    def request_error!(exception)
      # defined once the :ssrf_filter plugin is loaded
      ssrf_error = defined?(HTTPX::ServerSideRequestForgeryError) ? HTTPX::ServerSideRequestForgeryError : nil

      case exception
      when URI::Error, HTTPX::UnsupportedSchemeError
        raise Down::InvalidUrl, exception.message
      when ssrf_error
        raise Down::ForbiddenAddress, exception.message
      when HTTPX::ConnectionError
        raise Down::ConnectionError, exception.message
      when HTTPX::TimeoutError
        raise Down::TimeoutError, exception.message
      when OpenSSL::SSL::SSLError
        raise Down::SSLError, exception.message
      else
        raise exception
      end
    end

    # Defines some additional attributes for the returned Tempfile.
    module DownloadedFile
      attr_accessor :url #: String
      attr_accessor :headers #: Hash[String, untyped]
      attr_accessor :charset #: Encoding?
      attr_accessor :content_type #: String?

      #: () -> String?
      def original_filename
        Utils.filename_from_content_disposition(headers["Content-Disposition"]) ||
        Utils.filename_from_path(URI.parse(url).path.to_s)
      end
    end
  end
end

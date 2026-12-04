# Down

Down is a utility tool for streaming, flexible and safe downloading of remote
files. It can use `Net::HTTP`, [http.rb] or [HTTPX] as the backend HTTP library.

## Installation

```sh
bundle add down
```

## Downloading

The primary method is `Down.download`, which downloads the remote file into a
`Tempfile`:

```rb
require "down"

tempfile = Down.download("http://example.com/nature.jpg")
tempfile #=> #<Tempfile:/var/folders/k7/6zx6dx6x7ys3rv3srh0nyfj00000gn/T/20150925-55456-z7vxqz.jpg>
```

### Metadata

The returned `Tempfile` has some additional attributes extracted from the
response data:

```rb
tempfile.content_type      #=> "text/plain"
tempfile.original_filename #=> "document.txt"
tempfile.charset           #=> "utf-8"
```

### Maximum size

When you're accepting URLs from an outside source, it's a good idea to limit
the filesize (because attackers want to give a lot of work to your servers).
Down allows you to pass a `:max_size` option:

```rb
Down.download("http://example.com/image.jpg", max_size: 5 * 1024 * 1024) # 5 MB
# Down::TooLarge: file is too large (max is 5MB)
```

What is the advantage over simply checking size after downloading? Well, Down
terminates the download very early, as soon as it gets the `Content-Length`
header. And if the `Content-Length` header is missing, Down will terminate the
download as soon as the downloaded content surpasses the maximum size.

### Internal addresses

When you're accepting URLs from an outside source, the URL can also point to an
address that only your server can reach, such as `localhost`, a host on your
private network or a cloud metadata endpoint. This is known as server-side
request forgery (SSRF). With `allow_private: false` Down will refuse to connect
to IP addresses that aren't publicly routable:

```rb
Down.download("http://localhost:9200/_cat/indices", allow_private: false)
# Down::ForbiddenAddress: localhost doesn't resolve to a public IP address

Down.download("http://169.254.169.254/latest/meta-data/", allow_private: false)
# Down::ForbiddenAddress: 169.254.169.254 doesn't resolve to a public IP address
```

The check is made for the initial URL and for each redirect, and Down then
connects to the IP address it checked, so the host cannot resolve to a different
address when connecting (DNS rebinding). Loopback, private, link-local,
carrier-grade NAT, multicast and other special-purpose IPv4 and IPv6 ranges
are refused.

```rb
Down.open("http://example.com/image.jpg", allow_private: false)

# refuse them for all downloads
Down.backend Down::NetHttp.new(allow_private: false)
```

The option is supported by all backends (`Down::Httpx` uses HTTPX's
[`:ssrf_filter` plugin][httpx ssrf_filter]). When the request is made through a
proxy, it's the proxy that resolves the host and connects to it, so the address
cannot be checked. That's why all backends raise an `ArgumentError` when a proxy
is configured, and `Down::NetHttp` doesn't use the proxy from the `http_proxy`
environment variable. If you need to make requests through a proxy, refuse
non-public addresses on the proxy instead.

### Destination

By default the remote file will be downloaded into a temporary location and
returned as a `Tempfile`. If you would like the file to be downloaded to a
specific location on disk, you can specify the `:destination` option:

```rb
Down.download("http://example.com/image.jpg", destination: "/path/to/destination")
#=> nil
```

In this case `Down.download` won't have any return value, so if you need a File
object you'll have to create it manually.

You can also keep the tempfile, but override the extension:

```rb
tempfile = Down.download("http://example.com/some/file", extension: "txt")
File.extname(tempfile.path) #=> ".txt"
```

You can also override the default tempfile prefix:

```rb
tempfile = Down.download("http://example.com/image.jpg", tempfile_name: "custom-prefix")
File.basename(tempfile.path) #=> "custom-prefix20150925-55456-z7vxqz.jpg"
```

### Basic authentication

`Down.download` and `Down.open` will automatically detect and apply HTTP basic
authentication from the URL:

```rb
Down.download("http://user:password@example.org")
Down.open("http://user:password@example.org")
```

### Progress

`Down.download` supports `:content_length_proc`, which gets called with the
value of the `Content-Length` header as soon as it's received, and
`:progress_proc`, which gets called with current filesize whenever a new chunk
is downloaded.

```rb
Down.download "http://example.com/movie.mp4",
  content_length_proc: -> (content_length) { ... },
  progress_proc:       -> (progress)       { ... }
```

## Streaming

Down has the ability to retrieve content of the remote file *as it is being
downloaded*. The `Down.open` method returns a `Down::ChunkedIO` object which
represents the remote file on the given URL. When you read from it, Down
internally downloads chunks of the remote file, but only how much is needed.

```rb
remote_file = Down.open("http://example.com/image.jpg")
remote_file.size # read from the "Content-Length" header, nil if unknown

remote_file.read(1024) # downloads and returns first 1 KB
remote_file.read(1024) # downloads and returns next 1 KB

remote_file.eof? #=> false
remote_file.read # downloads and returns the rest of the file content
remote_file.eof? #=> true

remote_file.close # closes the HTTP connection and deletes the internal Tempfile
```

The size is `nil` when the server doesn't send a `Content-Length`. With the
Net::HTTP backend it's also `nil` when the response body is compressed, because
Net::HTTP decompresses it on the fly and the header holds the compressed size. If
you need the size, you can set your own `Accept-Encoding`, which turns off
decompression; the body may then need to be decompressed by hand if the server
sends it compressed anyway:

```rb
remote_file = Down.open("http://example.com/file.json", headers: { "Accept-Encoding" => "identity" })
```

The following IO methods are implemented:

* `#read` & `#readpartial`
* `#gets`
* `#seek`
* `#pos` & `#tell`
* `#eof?` & `#eof`
* `#rewind`
* `#close` & `#closed?`
* `#size` & `#length`

Additionally, `#rewindable?` tells you whether the IO can be rewound (see
[Caching](#caching)), and `#encoding=` changes the encoding that content is
returned in.

Since `Down::ChunkedIO` behaves like an IO, you can pass it to anything that
accepts one. For example, you can stream the remote file into another IO
without fully loading it into memory:

```rb
remote_file = Down.open("http://example.com/movie.mp4", rewindable: false)
File.open("movie.mp4", "wb") { |file| IO.copy_stream(remote_file, file) }
remote_file.close
```

### Caching

By default the downloaded content is internally cached into a `Tempfile`, so
that when you rewind the `Down::ChunkedIO`, it continues reading the cached
content that it had already retrieved.

```rb
remote_file = Down.open("http://example.com/image.jpg")
remote_file.read(1*1024*1024) # downloads, caches, and returns first 1MB
remote_file.rewind
remote_file.read(1*1024*1024) # reads the cached content
remote_file.read(1*1024*1024) # downloads the next 1MB
```

If you want to save on IO calls and on disk usage, and don't need to be able to
rewind the `Down::ChunkedIO`, you can disable caching downloaded content:

```rb
Down.open("http://example.com/image.jpg", rewindable: false)
```

### Yielding chunks

You can also yield chunks directly as they're downloaded via `#each_chunk`, in
which case the downloaded content is not cached into a file regardless of the
`:rewindable` option.

```rb
remote_file = Down.open("http://example.com/image.jpg")
remote_file.each_chunk { |chunk| ... }
remote_file.close
```

### Data

You can access the response status and headers of the HTTP request that was made:

```rb
remote_file = Down.open("http://example.com/image.jpg")
remote_file.data[:status]   #=> 200
remote_file.data[:headers]  #=> { "Content-Type" => "image/jpeg", ... } (header names are normalized)
remote_file.data[:response] # returns the response object
```

Note that a `Down::ResponseError` exception will automatically be raised if
response status was 4xx or 5xx.

### Down::ChunkedIO

The `Down.open` performs HTTP logic and returns an instance of
`Down::ChunkedIO`. However, `Down::ChunkedIO` is a generic class that can wrap
any kind of streaming. It accepts an `Enumerator` that yields chunks of
content, and provides IO-like interface over that enumerator, calling it
whenever more content is needed.

```rb
require "down/chunked_io"

Down::ChunkedIO.new(...)
```

* `:chunks` – `Enumerator` that yields chunks of content
* `:size` – size of the file if it's known (returned by `#size`)
* `:on_close` – called when streaming finishes or IO is closed
* `:data` - custom data that you want to store (returned by `#data`)
* `:rewindable` - whether to cache retrieved data into a file (defaults to `true`)
* `:encoding` - force content to be returned in specified encoding (defaults to `Encoding::BINARY`)

Here is an example of creating a streaming IO of a MongoDB GridFS file:

```rb
require "down/chunked_io"

mongo = Mongo::Client.new(...)
bucket = mongo.database.fs

content_length = bucket.find(_id: id).first[:length]
stream = bucket.open_download_stream(id)

io = Down::ChunkedIO.new(
  size: content_length,
  chunks: stream.enum_for(:each),
  on_close: -> { stream.close },
)
```

### Exceptions

Down tries to recognize various types of exceptions and re-raise them as one of
the `Down::Error` subclasses. This is Down's exception hierarchy:

* `Down::Error`
  * `Down::TooLarge`
  * `Down::InvalidUrl`
  * `Down::TooManyRedirects`
  * `Down::ResponseError`
    * `Down::NotModified`
    * `Down::ClientError`
      * `Down::NotFound`
    * `Down::ServerError`
  * `Down::ForbiddenAddress`
  * `Down::ConnectionError`
    * `Down::TimeoutError`
  * `Down::SSLError`

`Down::ResponseError` and its subclasses expose the backend's response object,
so you can inspect the status and headers of the failed response. `Down::NetHttp`
closes the connection before raising, so the response body isn't available:

```rb
begin
  Down.download("http://example.com/image.jpg")
rescue Down::ResponseError => exception
  exception.response # Net::HTTPResponse, HTTP::Response or HTTPX::Response
end
```

`Down::NotModified` is raised when the server returns a `304 Not Modified`
response, which happens when you send conditional request headers such as
`If-None-Match` or `If-Modified-Since`.

`Down::ForbiddenAddress` is raised when the [`:allow_private`](#internal-addresses)
option is disabled and the URL or a redirect points to a non-public IP address.

## Backends

The following backends are available:

* [Down::NetHttp](#downnethttp) (default)
* [Down::Http](#downhttp)
* [Down::Httpx](#downhttpx)

You can use the backend directly:

```rb
require "down/net_http"

Down::NetHttp.download("...")
Down::NetHttp.open("...")
```

Or you can set the backend globally (default is `:net_http`):

```rb
require "down"

Down.backend :http # use the Down::Http backend

Down.download("...")
Down.open("...")
```

You can also set the backend to an instance, which is useful for applying
default options to all downloads:

```rb
Down.backend Down::Http.new(headers: { "User-Agent" => "MyApp/1.0" })
```

### Down::NetHttp

The `Down::NetHttp` backend implements downloads using the [Net::HTTP] standard
library.

```rb
gem "down", "~> 6.0"
```
```rb
require "down/net_http"

tempfile = Down::NetHttp.download("http://nature.com/forest.jpg")
tempfile #=> #<Tempfile:/var/folders/k7/6zx6dx6x7ys3rv3srh0nyfj00000gn/T/20150925-55456-z7vxqz.jpg>

io = Down::NetHttp.open("http://nature.com/forest.jpg")
io #=> #<Down::ChunkedIO ...>
```

`Down::NetHttp.download` and `Down::NetHttp.open` make the request in the same
way, so they accept the same request options, and raise an `ArgumentError` for
unknown ones. The `Tempfile` returned by
`Down::NetHttp.download` is given the extension from the URL, and in addition
to the common [metadata](#metadata) it responds to `#url` (the URL after
redirects) and `#headers` (response headers).

#### Redirects

By default maximum of 2 redirects will be followed, but you can change it via
the `:max_redirects` option:

```rb
Down::NetHttp.download("http://example.com/image.jpg")                   # 2 redirects allowed
Down::NetHttp.download("http://example.com/image.jpg", max_redirects: 5) # 5 redirects allowed
Down::NetHttp.download("http://example.com/image.jpg", max_redirects: 0) # 0 redirects allowed

Down::NetHttp.open("http://example.com/image.jpg")                       # 2 redirects allowed
Down::NetHttp.open("http://example.com/image.jpg", max_redirects: 5)     # 5 redirects allowed
Down::NetHttp.open("http://example.com/image.jpg", max_redirects: 0)     # 0 redirects allowed
```

To avoid leaking credentials, `Down::NetHttp` doesn't send them to redirect
targets by default:

* the `Authorization` header is removed on any redirect
* basic authentication credentials (from the URL or
  `:http_basic_authentication`) are removed on redirects to an absolute URL,
  and kept only when the server redirects to a relative location
* the `Cookie` and `Proxy-Authorization` headers are removed on redirects to a
  different origin (scheme, host and port)

Header names are matched case-insensitively, and can be given as Strings or
Symbols.

Cookies set by a redirect response are forwarded only when the redirect stays
on the same origin.

If you trust the redirect targets and want credentials to be sent to them, you
can pass `auth_on_redirect: true`:

```rb
Down::NetHttp.download("http://user:password@example.com/image.jpg", auth_on_redirect: true)
Down::NetHttp.open("http://example.com/image.jpg", headers: { "Authorization" => "Bearer ..." }, auth_on_redirect: true)
```

#### Proxy

An HTTP proxy can be specified via the `:proxy` option:

```rb
Down::NetHttp.download("http://example.com/image.jpg", proxy: "http://proxy.org")
Down::NetHttp.open("http://example.com/image.jpg", proxy: "http://user:password@proxy.org")
```

Without the option, the proxy from the `http_proxy` environment variable is
used if it's set, which you can prevent with `proxy: false`.

#### Timeouts

Timeouts can be configured via the `:open_timeout` and `:read_timeout` options:

```rb
Down::NetHttp.download("http://example.com/image.jpg", open_timeout: 5)
Down::NetHttp.open("http://example.com/image.jpg", read_timeout: 10)
```

#### Headers

Request headers can be added via the `:headers` option:

```rb
Down::NetHttp.download("http://example.com/image.jpg", headers: { "Header" => "Value" })
Down::NetHttp.open("http://example.com/image.jpg", headers: { "Header" => "Value" })
```

#### SSL options

The `:ssl_ca_cert`, `:ssl_verify_mode`, `:ssl_min_version` and
`:ssl_max_version` options are supported:

```rb
Down::NetHttp.open("http://example.com/image.jpg",
  ssl_ca_cert:     "/path/to/cert",
  ssl_verify_mode: OpenSSL::SSL::VERIFY_PEER)
```

#### URI normalization

If the URL isn't parseable by `URI.parse`, `Down::NetHttp` will
attempt to normalize the URL using [Addressable::URI], URI-escaping
any potentially unescaped characters. You can change the normalizer
via the `:uri_normalizer` option:

```rb
# this skips URL normalization
Down::NetHttp.download("http://example.com/image.jpg", uri_normalizer: -> (url) { url })
```

#### Additional options

Basic authentication credentials can also be passed via the
`:http_basic_authentication` option:

```rb
Down::NetHttp.download("http://example.com/image.jpg", http_basic_authentication: ["john", "secret"])
```

You can also initialize the backend with default options:

```rb
net_http = Down::NetHttp.new(open_timeout: 3)

net_http.download("http://example.com/image.jpg")
net_http.open("http://example.com/image.jpg")
```

### Down::Http

The `Down::Http` backend implements downloads using the [http.rb] gem.

```rb
gem "down", "~> 6.0"
gem "http", "~> 6.0"
```
```rb
require "down/http"

tempfile = Down::Http.download("http://nature.com/forest.jpg")
tempfile #=> #<Tempfile:/var/folders/k7/6zx6dx6x7ys3rv3srh0nyfj00000gn/T/20150925-55456-z7vxqz.jpg>

io = Down::Http.open("http://nature.com/forest.jpg")
io #=> #<Down::ChunkedIO ...>
```

Some features that give the http.rb backend an advantage over `Net::HTTP`
include:

* Low memory usage (**10x less** than `Net::HTTP`)
* Proper SSL support
* Support for persistent connections
* Global timeouts (limiting how long the whole request can take)
* Chainable builder API for setting default options

#### Additional options

All additional options will be forwarded to `HTTP::Client#request`:

```rb
Down::Http.download("http://example.org/image.jpg", headers: { "Foo" => "Bar" })
Down::Http.open("http://example.org/image.jpg", follow: { max_hops: 0 })
```

However, it's recommended to configure request options using http.rb's
chainable API, as it's more convenient than passing raw options.

```rb
Down::Http.open("http://example.org/image.jpg") do |client|
  client.timeout(connect: 3, read: 3)
end
```

You can also initialize the backend with default options:

```rb
http = Down::Http.new(headers: { "Foo" => "Bar" })
# or
http = Down::Http.new { |client| client.timeout(connect: 3) }

http.download("http://example.com/image.jpg")
http.open("http://example.com/image.jpg")
```

#### Request method

By default `Down::Http` makes a `GET` request to the specified endpoint, but you
can specify a different request method using the `:method` option:

```rb
Down::Http.download("http://example.org/image.jpg", method: :post)
Down::Http.open("http://example.org/image.jpg", method: :post)

down = Down::Http.new(method: :post)
down.download("http://example.org/image.jpg")
```

### Down::Httpx

The `Down::Httpx` backend implements downloads using the [HTTPX] gem, which
supports the HTTP/2 protocol, in addition to many other features.

```rb
gem "down", "~> 6.0"
gem "httpx", "~> 1.0"
```
```rb
require "down/httpx"

tempfile = Down::Httpx.download("http://nature.com/forest.jpg")
tempfile #=> #<Tempfile:/var/folders/k7/6zx6dx6x7ys3rv3srh0nyfj00000gn/T/20150925-55456-z7vxqz.jpg>

io = Down::Httpx.open("http://nature.com/forest.jpg")
io #=> #<Down::ChunkedIO ...>
```

It's implemented in much of the same way as `Down::Http`, so be sure to check
its docs for ways to pass additional options.

## Development

Install the dependencies and run the tests:

```
$ bundle install
$ bundle exec rake test
```

The tests run against a local httpbin app, so no network access is needed.

## License

[MIT](LICENSE.txt)

[httpx ssrf_filter]: https://honeyryderchuck.gitlab.io/httpx/wiki/SSRF-Filter
[Net::HTTP]: https://docs.ruby-lang.org/en/master/Net/HTTP.html
[http.rb]: https://github.com/httprb/http
[HTTPX]: https://github.com/HoneyryderChuck/httpx
[Addressable::URI]: https://github.com/sporkmonger/addressable

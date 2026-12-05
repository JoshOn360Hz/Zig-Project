# Frontend and HTTP implementation

**Josh Mansfield — 22013261**

I was responsible for the path from loading the page to completing the WebSocket upgrade. That includes the browser interface, its JavaScript client, the HTTP parser and routes written in Zig, and the build setup that embeds the page. The backend work begins with the socket transport and continues with WebSocket frames and room messages. Both areas currently use `src/server.zig`, so the split is by function rather than by whole file.

| Area I worked on | Source |
| --- | --- |
| Page structure and browser behaviour | `src/web/index.html` |
| Layout, states, and responsive styling | `src/web/style.css` |
| Request parsing and handshake calculation | `src/http.zig` |
| HTTP responses, routes, origin check, and upgrade | `respond`, `allowedOrigin`, and `processHttp` in `src/server.zig` |
| Module and test wiring | `build.zig` |

## Serving the interface

When a browser requests `/`, the backend socket loop reads the request into a client buffer. My `processHttp` function waits until the headers end at `\r\n\r\n`, calls `http.parseRequest`, and chooses a response based on the path. The parser requires an exact `GET ... HTTP/1.1` request line; it does not try to be a general HTTP server.

I embed the page and stylesheet at compile time:

~~~zig
const page = @embedFile("web/index.html");
const style = @embedFile("web/style.css");
~~~

The two ordinary page routes return those embedded bytes:

~~~zig
if (std.mem.eql(u8, request.path, "/") and !request.upgrade) {
    try respond(client.fd, "200 OK", "text/html; charset=utf-8", page);
    return false;
}
if (std.mem.eql(u8, request.path, "/style.css") and !request.upgrade) {
    try respond(client.fd, "200 OK", "text/css; charset=utf-8", style);
    return false;
}
~~~

`respond` writes the status line, content type, content length, and body. It also sends `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, and `Connection: close`. Returning `false` from `processHttp` tells the surrounding loop to close an ordinary HTTP connection after that response. Unknown paths receive `404`; a plain request to `/ws` receives `426 Upgrade Required`. Malformed requests receive `400`, and headers beyond the 8,192-byte limit receive `431`.

The executable serves the embedded version of each asset. After changing the HTML or CSS, I run `zig build` before refreshing the browser; a refresh alone would still receive the previous build.

## Performing the WebSocket upgrade

The same HTTP layer handles `GET /ws`. In `src/http.zig`, I parse header names without regard to ASCII case and check comma-separated `Upgrade` and `Connection` tokens. An upgrade must use WebSocket version `13` and a `Sec-WebSocket-Key` whose Base64 value decodes to exactly 16 bytes. This prevents an ordinary GET or a malformed handshake from entering the frame-processing path.

I compute the response value from the *text* of the supplied key and the WebSocket GUID:

~~~zig
pub fn acceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(magic);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var encoded: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, &digest);
    return encoded;
}
~~~

Before sending `101 Switching Protocols`, `allowedOrigin` checks any browser `Origin` against `http://127.0.0.1:<port>` or `http://localhost:<port>`. A client without an Origin header, such as the included terminal client, can connect. This check ties browser connections to the locally served page; it is not a login system.

After writing the `101` response, I mark the client as upgraded and keep bytes that may have arrived after the HTTP headers:

~~~zig
client.upgraded = true;
const remaining = client.used - header_end;
std.mem.copyForwards(u8, client.buffer[0..remaining], client.buffer[header_end..client.used]);
client.used = remaining;
~~~

That last step is important because the first WebSocket frame can arrive in the same TCP read as the upgrade request. The backend receives the upgraded client slot and parses those remaining bytes as frames. No second TCP connection is opened.

## Building the browser interface

I kept the page in one HTML file with a small script. The header contains a display-name input, connection indicator, and Copy link button. Below it are the conversation and the message composer. The message list is marked as a live region so newly added items can be announced:

~~~html
<ol id="messages" class="messages" aria-live="polite" aria-relevant="additions"></ol>
~~~

I disable the textarea and Send button while the socket is disconnected. The status text changes between Connecting, Connected, and Reconnecting. The socket URL comes from the current page location, so a custom port works without changing the script:

~~~js
const scheme = location.protocol === 'https:' ? 'wss:' : 'ws:';
const socket = new WebSocket(scheme + '//' + location.host + '/ws');
connection = socket;
~~~

When a socket closes, I schedule another connection attempt after 1.5 seconds. Each handler checks that its socket is still the current `connection` before changing the UI. This keeps an older socket's late event from overwriting the state of a newer connection. The app itself serves plain HTTP and `ws://` on loopback; the `wss:` branch simply derives the matching scheme from the page URL.

## Sending and displaying messages

The application payload is a display name, one newline byte, then message text. I trim and normalize the name, default to `Guest` when it is empty, and remember it in `localStorage` when storage is available. Enter sends; Shift + Enter inserts a line break. Before sending, I reject an empty trimmed message and enforce the protocol's byte limits:

~~~js
const payload = name + '\n' + text;
if (encoder.encode(name).length > 48 ||
    encoder.encode(text).length > 4000 ||
    encoder.encode(payload).length > 4096) {
  messageInput.setCustomValidity('Message is too long for this room.');
  messageInput.reportValidity();
  return;
}
connection.send(payload);
~~~

`TextEncoder` matters here because JavaScript string length counts code units, while the server's limits count UTF-8 bytes. This check gives immediate feedback in the browser; the backend still validates every received payload.

On receipt, I split at the first newline and build a list item for the message. I assign the displayed name and body with `textContent`:

~~~js
author.textContent = name;
bubble.textContent = text;
~~~

That makes user-supplied chat content display as text rather than HTML. I add a local timestamp when the message arrives and scroll the conversation to its bottom. I do not add the sender's message immediately on submit; it appears when the server broadcasts it back, just like messages from other clients.

## Styling and behaviour at different widths

I used CSS variables for the dark palette and a column layout that gives the conversation the available height while keeping the composer visible. Message bubbles preserve line breaks with `white-space: pre-wrap` and wrap long content with `overflow-wrap: anywhere`. At 600px and 380px, media queries reduce spacing and input widths so the header and composer fit smaller screens. Keyboard focus remains visible, and this rule removes transitions when the user prefers reduced motion:

~~~css
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after { transition: none !important; }
}
~~~

The Copy link button copies the current page URL and briefly shows success or failure. Because the server binds to `127.0.0.1`, that URL is useful on the same computer. Chat history lives only in each tab's DOM; refreshing a tab clears its visible messages.

## How I verify this work

The tested toolchain is Zig `0.17.0-dev.2329+1b7a78122`. From the project root I use:

~~~sh
zig build test
zig build
./zig-out/bin/zig-ws serve
~~~

The Zig tests in `src/http.zig` check the documented handshake accept value, mixed-case upgrade tokens, and a rejected malformed upgrade. For the HTTP routes, I expect `curl -i http://127.0.0.1:9001/` to return `200` with HTML and a plain `curl -i http://127.0.0.1:9001/ws` to return `426`.

I then open the page in two tabs, use different names, send in both directions, and check that both tabs receive both messages. I check Enter versus Shift + Enter, the small-screen layout, clipboard feedback, and the Reconnecting state after restarting the server. These browser checks are manual; `zig build test` does not launch a browser. The exact wire rules are in [protocol details](docs/protocol.md), and the [backend README](README-backend.md) follows the connection after the upgrade.

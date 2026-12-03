### module http.request
(: "Words that build and read partial or complete request dictionaries. The recognized fields are ``
    `method ``, `` `target ``, `` `path ``, `` `query ``, `` `headers ``, `` `body ``, `` `peer ``,
    `` `params ``, and `` `follow-redirects ``, and every field is optional. `http.server` handlers
    receive every field except `` `params `` and `` `follow-redirects ``: `http.server.route` may
    add `` `params ``, and only `http.send` reads `` `follow-redirects ``. The words here build an
    outbound request, read an absent `` `headers ``, `` `query ``, or `` `body `` as its empty
    default, and return updated copies; they never change the original. A word given a malformed
    request dictionary, or a name that is not a string, raises `` `type ``.")
(
 ### defp type-error
 (message -- error : "Build a `type error with `message`.")
 (`type error.new swap error.with-message) `type-error defp

 ### defp domain-error
 (message -- error : "Build a `domain error with `message`.")
 (`domain error.new swap error.with-message) `domain-error defp

 ### defp string-list?
 (value -- bool : "Return 1 for a list of strings.")
 (dup type `list match? ((str.str?) all?) (pop 0) if) `string-list? defp

 ### defp header-pair?
 (pair -- bool :
  "Return 1 for a [name values] entry with a lowercased string name and a list of string values.")
 (dup first dup str.str? (dup str.lower match?) (pop 0) if (1 at string-list?) (pop 0) if)
 `header-pair? defp

 ### defp headers?
 (value -- bool : "Return 1 for a dict from ASCII-lowercased string names to lists of strings.")
 (dup type `dict match? (dict.pairs (header-pair?) all?) (pop 0) if) `headers? defp

 ### defp params?
 (value -- bool : "Return 1 for a dict from string names to string values.")
 (dup type `dict match? (dup dict.keys (str.str?) all? swap dict.vals (str.str?) all? and) (pop 0)
  if) `params? defp

 ### defp string-field?
 (name request -- bool : "Return 1 when an optional request field is absent or a string.")
 (swap dup2 has? (at str.str?) (pop pop 1) if) `string-field? defp

 ### def valid?
 (value -- bool :
  "Return 1 for a partial or complete request dictionary that contains only recognized fields:
   string `` `method ``, `` `target ``, `` `path ``, `` `query ``, and `` `peer ``; a `` `headers ``
   dictionary from ASCII-lowercased string names to lists of strings; a byte-list `` `body ``; a ``
   `params `` dictionary from string names to string values; and a 0 or 1 `` `follow-redirects ``.
   Every field is optional. Return 0 for any other value; `valid?` never raises.")
 (dup type `dict match?
  (dup dict.keys [method target path query headers body peer params follow-redirects] in? (1 match?)
   all?
   (dup [method target path query peer] swap (string-field?) cons all?
    over `headers {} dict.get headers? and
    over `body [] dict.get bytes? and
    over `params {} dict.get params? and
    over `follow-redirects 1 dict.get dup 0 match? swap 1 match? or and
    nip)
   (pop 0)
   if)
  (pop 0)
  if) `valid? def

 ### defp checked
 (request -- request : "Return a partial or complete request dict or raise `type.")
 (dup valid? "expected a request dict with recognized, well-typed fields"
  type-error assert) `checked defp

 ### defp checked-string
 (value message -- value : "Return a string or raise `type with the message.")
 (|value message| value str.str? message type-error assert value) `checked-string defp

 ### def new
 (method target -- request :
  "Return an outbound request with the method, the target URL, `{}` headers, and `[]` body, ready
   for `http.send`. The `` `path ``, `` `query ``, and `` `peer `` fields describe a received
   request, so only `http.server` sets them. A method or target that is not a string raises `` `type
   ``.")
 ("http.request.new expects a string target" checked-string
  swap "http.request.new expects a string method" checked-string swap
  (|method target| `method method `target target `headers {} `body [] 8 pack dict.from-kvs)
  apply) `new def

 ### def header
 (request name -- values :
  "Return the list of values of a header, matching the name regardless of letter case, or `()` when
   the header is absent. A value that is not a request, or a name that is not a string, raises ``
   `type ``.")
 ("http.request.header expects a string header name" checked-string str.lower
  swap checked `headers {} dict.get swap () dict.get) `header def

 ### def header?
 (request name -- bool : "Return 1 when the request carries the header under any letter case.")
 (header len 0 >) `header? def

 ### defp hex-digit?
 (char -- bool : "Return 1 for an ASCII hexadecimal digit.")
 (dup dup \0 >= swap \9 <= and
  over dup \a >= swap \f <= and or
  swap dup \A >= swap \F <= and or) `hex-digit? defp

 ### defp decode-escape
 (part -- bytes : "Decode the leading %XX of a split part and append the rest as UTF-8.")
 (dup len 2 >= "http.request.query found a truncated percent escape" domain-error assert
  dup 2 take dup (hex-digit?) all?
  "http.request.query found a malformed percent escape" domain-error assert
  "0x" swap cat int wrap swap 2 drop bytes cat) `decode-escape defp

 ### defp percent-decode
 (text -- text :
  "Decode %XX escapes into UTF-8 text. A malformed escape or invalid UTF-8 raises `domain.")
 ("%" str.split dup first bytes swap rest (decode-escape) each raze cat chars) `percent-decode defp

 ### defp query-pair
 (params part -- params :
  "Decode one key=value part into the params dict. A later key replaces an earlier one.")
 ("=" str.split dup first percent-decode swap rest "=" str.join percent-decode put) `query-pair defp

 ### def query
 (request -- params :
  "Parse the request's `` `query `` string, such as `\"a=1&b=%2Fx&c\"`, into a dictionary from
   string keys to string values, such as `{\"a\" \"1\" \"b\" \"/x\" \"c\" \"\"}`. The string is
   split into `&`-separated pairs, and each pair is split at its first `=`. A pair without `=` maps
   its key to `\"\"`, empty pieces are ignored, and a later duplicate key replaces an earlier one.
   `%XX` escapes are decoded in keys and values, and the decoded text must be valid UTF-8; `+` is
   left as it is. An empty query returns `{}`. A `%` that is not followed by two hexadecimal digits,
   or a decoded key or value that is not valid UTF-8, raises `` `domain ``. A value that is not a
   request raises `` `type ``.")
 (checked `query "" dict.get "&" str.split ("" match? not) filter
  {} swap (query-pair) fold) `query def

 ### def param
 (request name -- value :
  "Return the route parameter that `http.server.route` bound under the name. A request without that
   parameter raises `` `domain ``. A value that is not a request, or a name that is not a string,
   raises `` `type ``.")
 ("http.request.param expects a string parameter name" checked-string
  (|request name|
   request checked `params {} dict.get
   dup name has? "http.request.param found no such route parameter" domain-error assert
   name at)
  apply) `param def

 ### def text
 (request -- string :
  "Return the body decoded as UTF-8 text. A body that is not valid UTF-8 raises `` `domain ``, as
   `chars` does.")
 (checked `body [] dict.get chars) `text def

 ### def json
 (request -- value :
  "Return the body parsed as JSON. The word applies `chars` and then `json.parse`, so a body that is
   not UTF-8 or not JSON fails as those words fail.")
 (text json.parse) `json def

 ### def with-header
 (request name value -- request :
  "Return the request with a value added under the ASCII-lowercased header name. The value is a
   string or a list of strings, and it is appended to the values already there. A name that is not a
   string, or a value of another kind, raises `` `type ``.")
 (dup str.str? (wrap) () if
  dup string-list? "http.request.with-header expects a string or a list of strings" type-error
  assert
  swap "http.request.with-header expects a string header name" checked-string str.lower
  (|request value name|
   request checked `headers {} dict.get name () dict.get value cat
   request `headers {} dict.get name rolldown put
   request `headers rolldown put)
  apply) `with-header def

 ### def with-body
 (request body -- request :
  "Return the request with a new body: a byte list as given, or a string encoded as UTF-8. A value
   of another kind raises `` `type ``.")
 (dup str.str? (bytes) () if
  dup bytes? "http.request.with-body expects a string or byte list" type-error assert
  swap checked `body rolldown put) `with-body def

 ### def with-param
 (request name value -- request :
  "Return the request with a route parameter bound under the name, as `http.server.route` does. A
   name or value that is not a string raises `` `type ``.")
 ("http.request.with-param expects a string value" checked-string
  swap "http.request.with-param expects a string parameter name" checked-string swap
  (|request name value| request checked `params {} dict.get name value put request `params rolldown
   put)
  apply) `with-param def
) `http.request @defm

### module path
(: "Lexical operations over slash-separated path strings. Every argument and result is a string of
    Unicode scalar values; the separator is always `/`, and no word reads the filesystem, consults
    the working directory, follows links, or applies drive-letter, backslash, case-folding, or
    Unicode-normalization rules. Normalization is lexical: it never proves that a path stays within
    a directory, which is why `fs` accepts only the canonical grammar and enforces containment at
    its directory handles.")
(
 ### defp checked
 (value message -- string : "Validate a string argument or raise `type with the message.")
 (|value message| value str.str? `type error.new message error.with-message assert value) `checked
 defp

 ### def absolute?
 (path -- bool : "Return 1 exactly when the path begins with `/`.")
 ("path.absolute? expects a string path" checked "/" str.starts?) `absolute? def

 ### def relative?
 (path -- bool : "Return 1 when the path does not begin with `/`: the complement of `absolute?`.")
 ("path.relative? expects a string path" checked "/" str.starts? not) `relative? def

 ### defp skip-component?
 (part -- bool : "Return 1 for an empty or `.` component, which normalization drops.")
 (dup "" match? swap "." match? or) `skip-component? defp

 ### defp poppable?
 (parts -- bool : "Return 1 when the last retained component is real rather than a leading `..`.")
 (dup len 0 > (last ".." match? not) (pop 0) if) `poppable? defp

 ### defp pop-component
 (parts -- parts : "Drop the last retained component.")
 (dup len 1 - take) `pop-component defp

 ### defp append-part
 (state part -- state : "Retain one component.")
 (over `parts at swap append `parts swap put) `append-part defp

 ### defp parent-step
 (state -- state :
  "Apply one `..` component: pop a real component, clamp at an absolute root, or retain it.")
 (dup `parts at dup poppable?
  (pop-component `parts swap put)
  (pop dup `absolute at () (".." append-part) if)
  if) `parent-step defp

 ### defp clean-step
 (state part -- state : "Apply one raw component to the normalized component list.")
 (dup skip-component? (pop) (dup ".." match? (pop parent-step) (append-part) if) if) `clean-step
 defp

 ### def normalize
 (path -- path :
  "Lexically clean a slash path: collapse repeated separators and `.` components, resolve each `..`
   against a preceding component, keep leading `..` components in a relative path, clamp an absolute
   path at `/`, and return `.` for an empty result. Absolute paths remain absolute and relative
   paths remain relative.")
 ("path.normalize expects a string path" checked
  dup "/" str.starts?
  swap "/" str.split
  over `absolute swap `parts [] 4 pack dict.from-kvs
  swap (clean-step) fold
  `parts at "/" str.join
  swap ("/" swap cat) () if
  dup "" match? (pop ".") () if) `normalize def

 ### def join
 (segments -- path :
  "Join a list of string segments with `/` and normalize the result. Empty segments are ignored; an
   empty or all-empty list yields `.`. A value that is not a list, or a member that is not a string,
   raises `` `type ``.")
 (dup type `list match?
  `type error.new "path.join expects a list of string segments" error.with-message assert
  dup (str.str?) all?
  `type error.new "path.join expects a list of string segments" error.with-message assert
  ("" match? not) filter "/" str.join normalize) `join def

 ### def dirname
 (path -- path :
  "Return the normalized directory portion before the last slash, or `.` when the path has no slash.
   `dirname` of `/a` is `/`.")
 ("path.dirname expects a string path" checked
  "/" str.split
  dup len 1 =
  (pop ".")
  (pop-component "/" str.join "/" cat normalize)
  if) `dirname def

 ### defp strip-trailing-slashes
 (path -- path : "Remove every trailing slash.")
 (dup "/" str.ends? (pop-component strip-trailing-slashes) () if) `strip-trailing-slashes defp

 ### def basename
 (path -- name :
  "Return the last element after trailing slashes are removed: `/` for a path of only slashes and
   `.` for an empty path.")
 ("path.basename expects a string path" checked
  dup "" match?
  (pop ".")
  (strip-trailing-slashes dup "" match? (pop "/") ("/" str.split last) if)
  if) `basename def

 ### def extension
 (path -- extension :
  "Return the suffix beginning at the final dot of the last element, including the dot, or the empty
   string when that element has no dot: `.gz` for `x/y.tar.gz`, `.bashrc` for `.bashrc`, and `.` for
   `a.`.")
 ("path.extension expects a string path" checked
  "/" str.split last "." str.split
  dup len 1 =
  (pop "")
  (last "." swap cat)
  if) `extension def

 ### def components
 (path -- components :
  "Normalize the path and return its non-separator components as a list of strings. `.` and `/`
   yield an empty list; retained leading `..` components remain; absoluteness is observable only
   through `absolute?`.")
 ("path.components expects a string path" checked normalize
  dup "." match? (pop []) ("/" str.split ("" match? not) filter) if) `components def

 ### defp valid-component?
 (component -- bool : "Test one component of the canonical `fs` grammar.")
 (|c| c "" match? not c "." match? not and c ".." match? not and c "\u{0}" str.contains? not and)
 `valid-component? defp

 ### def valid-relative?
 (path -- bool :
  "Return 1 when the string is a canonical relative path accepted by `fs`: `.` alone, or nonempty
   components separated by single slashes with no `.`, `..`, or NUL component and no leading or
   trailing slash. This predicate never normalizes; normalize first when accepting untrusted text.")
 ("path.valid-relative? expects a string path" checked
  dup "." match?
  (pop 1)
  (dup "" match? (pop 0) ("/" str.split (valid-component?) all?) if)
  if) `valid-relative? def
) `path @defm

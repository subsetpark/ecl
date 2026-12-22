### module pkg.command
# The installed application's command-line interface uses only public ECL APIs.
(
 ### defp require
 (condition -- : "Reject unsupported package command arguments.")
 (`domain error.new
  "usage: ecl pkg init [name] | add <name> <version> <https-url> | add <https-git-url> --tag|--commit <revision> | sync|update [--offline] | verify | tree | why <module> | gc <retained-lock>..."
  error.with-message assert) `require defp

 ### defp offline
 (arguments -- bool : "Recognize the single optional offline flag.")
 (dup len 1 <= require (empty?) (pop 0)
  (first "--offline" match? dup require) if) `offline defp

 ### defp project-close
 (project -- : "Release the application-owned project directory.")
 (`directory at port.close) `project-close defp

 ### defp read-lock
 (project -- lock : "Read the portable project resolution.")
 (`directory at "ecl.lock" fs.read-text pkg.resolution.read) `read-lock defp

 ### defp synchronize
 (arguments update -- : "Run explicitly selected resolution policy and install the result.")
 (|arguments update|
  arguments offline pkg.project.find update (synchronize-project) cons apply) `synchronize defp

 ### defp synchronize-project
 (offline project update -- : "Install the selected packages while preserving caller context.")
 (|offline project update|
  project update offline pkg.install.synchronize
  project read-lock `packages at dict.size wrap "synced {} packages" str.format io.print
  project project-close) `synchronize-project defp

 ### defp sync
 (arguments -- :
  "Install the packages that the portable root lock selects, or resolve the dependencies and write
   the lock when none exists.")
 (0 synchronize) `sync defp

 ### defp update
 (arguments -- : "Explicitly resolve the manifest's dependency graph again.")
 (1 synchronize) `update defp

 ### defp init
 (arguments -- : "Initialize an ordinary local-source project and portable empty lock.")
 (dup len 1 <= require (empty?) (pop host.cwd path.basename) (first) if
  dup pkg.name.valid? require
  {} `path host.cwd put `directory host.cwd fs.open-dir put
  (|name project|
   project pkg.project.lock name project initialize port.close project project-close) apply) `init
 defp

 ### defp absent
 (path directory -- : "Never overwrite pre-existing project state during initialization.")
 (swap fs.exists? not `domain error.new "pkg init requires absent project state files"
  error.with-message assert)
 `absent defp

 ### defp initialize
 (name project -- : "Publish initial project state without overwriting any.")
 (|name project|
  ["ecl.pkg" "ecl.lock"] project `directory at (absent) cons for
  project `directory at "src" fs.mkdirs
  {format 2 version "0.1.0" sources ["src/**/*.ecl"] requires {}} `name name put
  project (initialize-manifest) cons apply) `initialize defp

 ### defp initialize-manifest
 (manifest project -- : "Create the manifest and its empty lock without package bootstrap.")
 (|manifest project|
  project `directory at "ecl.pkg" manifest pkg.manifest.write fs.create-text
  project `directory at "ecl.lock" manifest {} pkg.solver.resolve pkg.resolution.write
  fs.create-text
  manifest `name at wrap "initialized ecl.pkg for {}" str.format io.print) `initialize-manifest defp

 ### defp tree
 (arguments -- : "Show selected dependency edges from the portable root lock.")
 (empty? require pkg.project.find dup read-lock pkg.report.tree io.prin project-close) `tree defp

 ### defp why
 (arguments -- : "Explain one selected module owner.")
 (dup len 1 = require first pkg.project.find
  (|module project| project read-lock module pkg.report.why io.prin project project-close) apply)
 `why defp

 ### defp verify
 (arguments -- : "Verify the installed packages without any writes.")
 (empty? require pkg.project.find dup pkg.install.verify
  "verified installed packages" io.print project-close) `verify defp

 ### defp gc
 (arguments -- : "Collect only unretained shared downloads, never installed packages.")
 (pkg.gc.run wrap "removed {} cached archives" str.format io.print) `gc defp

 ### defp archive-requirement
 (arguments -- requirement bytes :
  "Fetch an explicitly declared archive and validate its claimed identity.")
 (|arguments|
  arguments first pkg.name.valid? require arguments 1 at pkg.version.validate pop
  arguments 2 at pkg.fetch.archive
  arguments (archive-bytes) cons apply) `archive-requirement defp

 ### defp archive-bytes
 (bytes arguments -- requirement bytes :
  "Hash only a validated source package with the requested name and version.")
 (|bytes arguments|
  bytes pkg.bundle.inspect `manifest at
  dup `name at arguments first match? require `version at arguments 1 at match? require
  {} `package arguments first put `version arguments 1 at put
  `source {kind archive} `url arguments 2 at put put `hash bytes pkg.fetch.hash put bytes)
 `archive-bytes defp

 ### defp git-requirement
 (arguments -- requirement bytes :
  "Resolve an explicit Git selector and obtain identity from the source manifest.")
 (|arguments|
  arguments 1 at ["--tag" "--commit"] swap (match?) cons any? require
  arguments first arguments 1 at "--tag" match? (`tag) (`commit) branch arguments 2 at pkg.fetch.git
  arguments first (git-snapshot) cons apply) `git-requirement defp

 ### defp git-snapshot
 (snapshot url -- requirement bytes :
  "Record both the resolved full commit and deterministic archive hash.")
 (|snapshot url|
  snapshot 1 at pkg.bundle.inspect `manifest at [name version] dict.take
  `package over `name at put `name del
  `source {kind git} `url url put `commit snapshot first put put
  `hash snapshot 1 at pkg.fetch.hash put snapshot 1 at) `git-snapshot defp

 ### defp add
 (arguments -- :
  "Explicitly edit the manifest; a changed dependency graph then requires pkg update.")
 (dup len 3 = require pkg.project.find
  (|arguments project|
   project pkg.project.lock
   arguments first pkg.name.url?
   arguments (git-requirement) cons arguments (archive-requirement) cons branch
   project (record) cons apply port.close project project-close) apply) `add defp

 ### defp record
 (requirement bytes project -- :
  "Cache validated bytes and atomically publish one manifest dependency edit.")
 (|requirement bytes project|
  requirement pkg.manifest.validate-requirement pop
  pkg.project.cache-path requirement `hash at bytes pkg.cache.write
  project pkg.project.manifest
  `requires over `requires at requirement `package at requirement put put
  pkg.manifest.write project `directory at "ecl.pkg" rolldown fs.publish-text
  requirement `package at requirement `version at pair "added {} {}; run pkg update to resolve"
  str.format io.print)
 `record defp

 ### def main
 (arguments -- :
  "Dispatch an installed package application command independently of project loading.")
 (dup empty? not require
  dup first
  {"init" (init) "add" (add) "sync" (sync) "update" (update) "verify" (verify) "tree" (tree) "why"
   (why) "gc" (gc)}
  (|arguments command commands|
   commands command has? require arguments 1 drop commands command at apply) apply) `main def
) `pkg.command @defm

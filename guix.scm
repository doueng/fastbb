;; fastbb for Guix: guix build -f guix.scm  builds build/fbb from this
;; checkout as the package fastbb, installed as bin/fbb. It is a static
;; aarch64 musl binary for the M1 (-Dcpu=apple_m1), with PCRE2, SQLite and
;; zlib's compressor compiled in from Guix's own pcre2, sqlite-next and zlib
;; sources, the versions build.zig expects. Installing it puts fbb on PATH;
;; nothing calls it in place of bb.
(use-modules (guix packages)
             (guix gexp)
             (guix build-system zig)
             ((guix licenses) #:prefix license:)
             (gnu packages compression)
             (gnu packages pcre)
             (gnu packages sqlite)
             (gnu packages zig)
             (ice-9 match))

(define %source-dir (dirname (current-filename)))

(define (source-file? file stat)
  ;; The checkout without build products, caches or VCS state.
  (not (member (basename file) '(".zig-cache" "zig-out" "build" "results" ".jj" ".git" ".cpcache"))))

(define-public fastbb
  (package
    (name "fastbb")
    (version "0.5.0")
    (source (local-file %source-dir "fastbb-checkout"
                        #:recursive? #t
                        #:select? source-file?))
    (build-system zig-build-system)
    (arguments
     (list
      #:zig zig-0.15
      #:zig-build-target "aarch64-linux-musl"
      #:zig-release-type "safe"
      #:install-source? #f
      #:zig-build-flags
      #~(list "-Dcpu=apple_m1" "-Dstrip=true" "-Dpcre2=/tmp/pcre2-src/pcre2-10.47"
              "-Dsqlite=/tmp/sqlite-src" "-Dzlib=/tmp/zlib-src")
      ;; build.zig's test step: the runtime's structure invariants.
      #:zig-test-flags
      #~(list "-Dpcre2=/tmp/pcre2-src/pcre2-10.47" "-Dsqlite=/tmp/sqlite-src" "-Dzlib=/tmp/zlib-src")
      #:phases
      #~(modify-phases %standard-phases
          (add-after 'unpack 'unpack-pcre2
            (lambda _
              (mkdir-p "/tmp/pcre2-src")
              (invoke "tar" "xf" #$(package-source pcre2) "-C" "/tmp/pcre2-src")))
          (add-after 'unpack 'unpack-zlib
            (lambda _
              (mkdir-p "/tmp/zlib-src")
              (invoke "tar" "xf" #$(package-source zlib) "-C" "/tmp/zlib-src"
                      "--strip-components=1")))
          (add-after 'unpack 'unpack-sqlite
            (lambda _
              (mkdir-p "/tmp/sqlite-src")
              (invoke "tar" "xf" #$(package-source sqlite-next) "-C" "/tmp/sqlite-src"
                      "--strip-components=1")))
          ;; zig-build-system points Zig at glibc; fbb links Zig's own musl.
          (add-after 'configure 'use-zig-musl
            (lambda _ (unsetenv "ZIG_LIBC")))
          ;; The core image is appended to the binary, and strip would cut it
          ;; off; -Dstrip=true strips before the image goes on.
          (delete 'strip)
          ;; build.zig installs fbb at the prefix's top, as build/fbb.
          (add-after 'install 'move-to-bin
            (lambda _
              (mkdir-p (string-append #$output "/bin"))
              (rename-file (string-append #$output "/fbb")
                           (string-append #$output "/bin/fbb")))))))
    (supported-systems '("aarch64-linux"))
    (home-page "https://github.com/doueng/fastbb")
    (synopsis "Babashka-compatible Clojure scripting runtime that starts in a millisecond")
    (description
     "fastbb runs Babashka scripts on a Zig interpreter with a mapped core
image: bb's built-ins, babashka.fs, babashka.process, cheshire and
babashka.http-client, held to bb's behaviour by a differential corpus.")
    (license license:epl1.0)))

fastbb

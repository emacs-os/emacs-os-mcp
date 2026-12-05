(asdf:defsystem #:mcp-fixture-warn
  :description "Fixture system whose only file compiles with warnings"
  :depends-on (#:mcp-fixture)
  :components ((:file "warn")))

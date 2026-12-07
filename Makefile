EMACS ?= emacs

EL = emacs-os-mcp-protocol.el emacs-os-mcp-http.el emacs-os-mcp-registry.el \
     emacs-os-mcp-events.el \
     emacs-os-mcp-tools.el emacs-os-mcp-slime.el emacs-os-mcp.el \
     emacs-os-mcp-profile.el

test: checkparens bytecompile ert

check: test

checkparens:
	@for f in $(EL); do \
	  $(EMACS) --batch --eval "(find-file \"$$f\")" --eval '(check-parens)' || exit 1; \
	  echo "OK: $$f parens balanced"; \
	done

bytecompile:
	@$(EMACS) --batch -L . --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile $(EL) && echo "OK: all files byte-compile cleanly"
	@rm -f *.elc

ert:
	@$(EMACS) --batch -L . -l ert -l test/emacs-os-mcp-test.el \
	  -f ert-run-tests-batch-and-exit

.PHONY: test check checkparens bytecompile ert

EMACS := $(if $(strip $(EMACS)),$(EMACS),$(if $(shell command -v elisp 2>/dev/null),elisp,emacs))
FULL_EMACS ?= $(if $(filter elisp %/elisp,$(EMACS)),emacs,$(EMACS))
BUN ?= bun
NODE ?= node
# A prepared stage3 build may hand its already-generated tools and package to
# the test invocation. The variable is consumed here and never exported, so
# child test processes cannot inherit a skip of a genuinely clean bootstrap.
REUSE_PREPARED_STAGE3 := $(ELISCRIPT_PREPARED_STAGE3)
unexport ELISCRIPT_PREPARED_STAGE3
BATCH_CLEANED := $(ELISCRIPT_BATCH_CLEANED)
unexport ELISCRIPT_BATCH_CLEANED
# The full original managed programs need more than V8's default 4 GiB heap.
# This is per Node process; a separate supervisor must bound the complete tree.
ELISCRIPT_NODE_HEAP_MIB ?= 12288
export NODE_OPTIONS ?= --max-old-space-size=$(ELISCRIPT_NODE_HEAP_MIB)
# The Node self-hosted suite exposes GC for completed compiler snapshots.
ELISCRIPT_TEST_PARALLEL ?= 1
export ELISCRIPT_TEST_PARALLEL
BUN_TEST_RUNNER ?= tools/testing/final-functional-scope.mjs
BUN_ARTIFACT_TEST_RUNNER ?= $(BUN_TEST_RUNNER)
SUITE_RUNNER ?= tools/testing/file-workers.mjs
SUITE_STEP = $(BUN) $(SUITE_RUNNER) --suite-step
SUITE_PREREQ = $(BUN) $(SUITE_RUNNER) --suite-prereq
SUITE_FINALIZE = $(BUN) $(SUITE_RUNNER) --suite-finalize
ifeq ($(origin ELISCRIPT_SUITE_RUN_ID),undefined)
ELISCRIPT_SUITE_RUN_ID := $(shell sh -c 'printf "%s-%s-%s" "$$(date +%s)" "$$PPID" "$$RANDOM"')
endif
export ELISCRIPT_SUITE_RUN_ID
ifeq ($(ELISCRIPT_SKIP_RETAINED_ACCEPTANCE),1)
CONTRACT_RETAINED_STEPS =
else
CONTRACT_RETAINED_STEPS = ,check-contracts/acceptance-m13-01,check-contracts/acceptance-finalize,check-contracts/compatibility-matrix
endif
CONTRACT_SUITE_STEPS = check-contracts/conformance,check-contracts/compatibility-corpus,check-contracts/progress,check-contracts/diagnostics,check-contracts/parity,check-contracts/debugging$(CONTRACT_RETAINED_STEPS),check-contracts/acceptance-m13-04,check-contracts/surface,check-contracts/generate-api,check-contracts/render-workflow,check-contracts/documentation,check-contracts/onboarding-m13-02,check-contracts/rehearse-m13-03,check-contracts/integrity
CORE_SUITE_STEPS = $(CONTRACT_SUITE_STEPS),test-core/ert,test-core/bun-files,test-core/node-selfhosted,test-core/cli-test,test-core/project-cli-test,test-core/check-cli-test,test-core/format-cli-test
APPLICATION_PREREQ_STEPS = prepare-application-assets/build-browser,prepare-application-assets/build-dogfood-browser
APPLICATION_SUITE_STEPS = $(APPLICATION_PREREQ_STEPS),test-applications/ert,test-applications/bun-files,test-applications/application-cli
ORIGINALS_SUITE_STEPS = test-pre-bootstrap-originals/node-originals
FULL_TEST_SUITE_STEPS = $(CORE_SUITE_STEPS),$(APPLICATION_SUITE_STEPS),$(ORIGINALS_SUITE_STEPS)
ARTIFACT_SUITE_STEPS = prepare-bootstrap-artifacts,artifact-bun-files,artifact-node-selfhosted
RELEASE_CI_SUITE_STEPS = check-release-workflow,bootstrap-selfhosted-tests,prepare-release-package,check-stage3-targets,check-release-package,$(ARTIFACT_SUITE_STEPS)
PLATFORM_CI_SUITE_STEPS = check-release-workflow,platform-selfhosted-tests,prepare-release-package,check-release-package,platform-artifact-tests,strict-byte-compile
ELISCRIPT_JS_RUNTIME ?= $(shell command -v node)
BOOTSTRAP_RELEASE_OUT ?= dist/bootstrap-release
BOOTSTRAP_RELEASE_MANIFEST ?= $(BOOTSTRAP_RELEASE_OUT)/bootstrap.json
NATIVE_TARGET ?= $(if $(filter Linux,$(shell uname -s)),arm64-linux,arm64-macos)
STAGE3_FUNCTIONAL_RUNTIME_PROFILE ?=
STAGE3_FUNCTIONAL_RUNTIME_OPTION = $(if $(strip $(STAGE3_FUNCTIONAL_RUNTIME_PROFILE)),--functional-runtime-profile $(STAGE3_FUNCTIONAL_RUNTIME_PROFILE),)

.PHONY: bootstrap-release verify-bootstrap check-stage3-targets prepare-release-package check-release-package compiler-release-ci compiler-platform-ci check-release-workflow

# All compiler hosts in this release are JavaScript. Binary targets below are
# generated user programs, never alternative compiler hosts.
# Formal complete builds always clean non-Git outputs first so every batch
# reconstructs seed and Stage 0..3 strictly from maintained Git sources.
bootstrap-release:
	EMACS="$(EMACS)" ./bin/eliscript-clean
	EMACS="$(EMACS)" ./bin/eliscript-clean --check --quiet
	ELISCRIPT_BATCH_CLEANED=1 $(MAKE) bootstrap-backends
	ELISCRIPT_JS_RUNTIME="$(ELISCRIPT_JS_RUNTIME)" $(EMACS) --batch -Q -l tools/backends/bootstrap.el --stage0 --output "$(BOOTSTRAP_RELEASE_OUT)/stage0"
	$(NODE) tools/backends/dist/release-cli.mjs bootstrap --stage0-manifest "$(BOOTSTRAP_RELEASE_OUT)/stage0/stage0.json" --output "$(BOOTSTRAP_RELEASE_OUT)"

# Recheck an existing complete product closure without rebuilding or preparing it.
verify-bootstrap:
	@$(NODE) tools/backends/dist/release-cli.mjs verify-bootstrap --bootstrap-manifest "$(BOOTSTRAP_RELEASE_MANIFEST)"

# Deliberately does not rebuild an already authenticated four-stage chain.
check-stage3-targets: prepare-release-package
	$(NODE) --expose-gc tools/backends/dist/release-cli.mjs targets --bootstrap-manifest "$(BOOTSTRAP_RELEASE_MANIFEST)" --output "$(BOOTSTRAP_RELEASE_OUT)/targets" --native-target "$(NATIVE_TARGET)" $(STAGE3_FUNCTIONAL_RUNTIME_OPTION)

prepare-release-package:
	$(NODE) tools/backends/dist/release-cli.mjs prepare-release-package --bootstrap-manifest "$(BOOTSTRAP_RELEASE_MANIFEST)"
	$(BUN) run build:browser

# Validate the actual compact archive, not merely the checkout's modules.
check-release-package: prepare-release-package
	ELISCRIPT_RELEASE_PACKAGE_BOOTSTRAP_MANIFEST=dist/stage3-release.json $(NODE) --test --test-concurrency=1 tests/release-package-install-selfhosted.test.mjs

check-release-workflow:
	$(NODE) tools/ci/dist/compiler-release.mjs --check

# Cross-platform build and actual installed three-target execution. The full
# corpus remains in compiler-release-ci; this gate never claims its coverage.
compiler-platform-ci: bootstrap-release
	$(MAKE) verify-bootstrap
	$(SUITE_STEP) compiler-platform-ci check-release-workflow "" -- $(NODE) tools/ci/dist/compiler-release.mjs --check
	ELISCRIPT_TEST_FIXTURE_ROOT="$(CURDIR)" $(SUITE_STEP) compiler-platform-ci platform-selfhosted-tests "" -- $(NODE) --test --test-concurrency=1 tests/stage3-targets-selfhosted.test.mjs tests/bootstrap-release-integration-selfhosted.test.mjs
	$(SUITE_PREREQ) compiler-platform-ci prepare-release-package "" -- $(MAKE) prepare-release-package
	ELISCRIPT_RELEASE_PACKAGE_BOOTSTRAP_MANIFEST=dist/stage3-release.json ELISCRIPT_TEST_FIXTURE_ROOT="$(CURDIR)" $(SUITE_STEP) compiler-platform-ci check-release-package prepare-release-package -- $(NODE) --test --test-concurrency=1 tests/release-package-install-selfhosted.test.mjs
	$(SUITE_STEP) compiler-platform-ci platform-artifact-tests prepare-release-package -- $(BUN) $(BUN_ARTIFACT_TEST_RUNNER) ./tests/package-surface.test.mjs
	$(SUITE_STEP) compiler-platform-ci strict-byte-compile "" -- $(MAKE) byte-compile
	@$(SUITE_FINALIZE) compiler-platform-ci "$(PLATFORM_CI_SUITE_STEPS)"

compiler-release-ci: bootstrap-release
	$(MAKE) verify-bootstrap
	$(SUITE_STEP) compiler-release-ci check-release-workflow "" -- $(NODE) tools/ci/dist/compiler-release.mjs --check
	ELISCRIPT_TEST_FIXTURE_ROOT="$(CURDIR)" $(SUITE_STEP) compiler-release-ci bootstrap-selfhosted-tests "" -- $(NODE) --test --test-concurrency=1 tests/bootstrap-js-stages-selfhosted.test.mjs tests/stage3-targets-selfhosted.test.mjs tests/bootstrap-release-integration-selfhosted.test.mjs
	$(SUITE_PREREQ) compiler-release-ci prepare-release-package "" -- $(MAKE) prepare-release-package
	$(SUITE_STEP) compiler-release-ci check-stage3-targets prepare-release-package -- $(NODE) --expose-gc tools/backends/dist/release-cli.mjs targets --bootstrap-manifest "$(BOOTSTRAP_RELEASE_MANIFEST)" --output "$(BOOTSTRAP_RELEASE_OUT)/targets" --native-target "$(NATIVE_TARGET)"
	ELISCRIPT_RELEASE_PACKAGE_BOOTSTRAP_MANIFEST=dist/stage3-release.json ELISCRIPT_TEST_FIXTURE_ROOT="$(CURDIR)" $(SUITE_STEP) compiler-release-ci check-release-package prepare-release-package -- $(NODE) --test --test-concurrency=1 tests/release-package-install-selfhosted.test.mjs
	# Reuse the already generated and authenticated cohort. Rebuilding here
	# would replace the installed stage3 runtime with an Emacs bootstrap product.
	ELISCRIPT_PREPARED_STAGE3=1 ELISCRIPT_DEFER_SUITE_FINALIZE=1 $(MAKE) test-bootstrap-artifacts
	@$(SUITE_FINALIZE) compiler-release-ci "$(RELEASE_CI_SUITE_STEPS)"

.PHONY: test test-pre-bootstrap test-pre-bootstrap-originals test-bootstrap-artifacts test-core test-editor test-applications check-contracts byte-compile byte-compile-org byte-compile-all bootstrap-backends
test: test-core test-applications

test: test-pre-bootstrap-originals
	@$(SUITE_FINALIZE) test "$(FULL_TEST_SUITE_STEPS)"

# Source/runtime functionality closes before formal self-recompilation. These
# artifact consumers stay in the complete release gate and run after a real final
# stage3 exists; a missing receipt must fail, never trigger a synthetic fixture.
test-pre-bootstrap: test-core test-applications test-pre-bootstrap-originals
	@$(SUITE_FINALIZE) test "$(FULL_TEST_SUITE_STEPS)"

# The suite runner is a generated artifact (see `tools/backends/bootstrap.el`);
# a clean checkout has no `tools/testing/*.mjs` until the Emacs bootstrap runs.
# Declare the dependency explicitly because `test` lists this target in the rule
# that owns the recipe, so GNU Make builds it before `test-core` reaches
# `check-contracts`.
test-pre-bootstrap-originals: bootstrap-backends
	ELISCRIPT_PRE_BOOTSTRAP_FUNCTIONAL=1 ELISCRIPT_TEST_FIXTURE_ROOT="$(CURDIR)" $(SUITE_STEP) test test-pre-bootstrap-originals/node-originals "" -- $(NODE) --test --test-concurrency=1 ./tests/compiler-corpus-original-regressions-selfhosted.test.mjs
	$(if $(filter test test-pre-bootstrap,$(MAKECMDGOALS)),,@$(SUITE_FINALIZE) test "$(ORIGINALS_SUITE_STEPS)")

test-bootstrap-artifacts:
ifeq ($(REUSE_PREPARED_STAGE3),1)
	@test -f "$(BOOTSTRAP_RELEASE_MANIFEST)" && \
		test -f dist/stage3-release.json && \
		$(NODE) tools/backends/dist/release-cli.mjs verify-prepared-stage3 >/dev/null
else
	$(MAKE) bootstrap-release
	$(MAKE) prepare-release-package
endif
	$(SUITE_PREREQ) compiler-release-ci prepare-bootstrap-artifacts $(if $(filter 1,$(ELISCRIPT_DEFER_SUITE_FINALIZE)),prepare-release-package,"") -- sh -c 'test -f "$(BOOTSTRAP_RELEASE_MANIFEST)" && test -f dist/stage3-release.json'
	$(SUITE_STEP) compiler-release-ci artifact-bun-files prepare-bootstrap-artifacts -- $(BUN) $(BUN_ARTIFACT_TEST_RUNNER) ./tests/package-surface.test.mjs ./tests/compiler-browser-session.test.mjs
	ELISCRIPT_PRE_BOOTSTRAP_FUNCTIONAL=0 ELISCRIPT_TEST_FIXTURE_ROOT="$(CURDIR)" $(SUITE_STEP) compiler-release-ci artifact-node-selfhosted prepare-bootstrap-artifacts -- $(NODE) --test --test-concurrency=1 ./tests/compiler-corpus-tools-cli-selfhosted.test.mjs ./tests/compiler-matrix-archive-debug-selfhosted.test.mjs ./tests/compiler-corpus-original-regressions-selfhosted.test.mjs
	$(if $(filter 1,$(ELISCRIPT_DEFER_SUITE_FINALIZE)),,@$(SUITE_FINALIZE) compiler-release-ci "$(ARTIFACT_SUITE_STEPS)")

test-core: check-contracts
	$(SUITE_STEP) test test-core/ert "" -- $(EMACS) --batch -Q -L compiler -L editor -L tools -L tools/org -L tools/worker -L tests \
		-l tests/eliscript-tests.el \
		-l tests/eliscript-analyzer-depth-tests.el \
		-l tests/eliscript-lower-depth-tests.el \
		-l tests/eliscript-emitter-depth-tests.el \
		-l tests/eliscript-emitted-alias-tests.el \
		-l tests/eliscript-ir-await-cache-tests.el \
		-l tests/eliscript-reader-preprocess-tests.el \
		-l tests/eliscript-number-spelling-tests.el \
		-l tests/eliscript-transient-depth-tests.el \
		-l tests/eliscript-portable-depth-tests.el \
		-l tests/eliscript-evaluation-tests.el \
		-l tests/eliscript-project-tests.el \
		-l tests/eliscript-repl-tests.el \
		-l tests/eliscript-worker-tests.el \
		-l tests/eliscript-service-tests.el \
		-l tests/eliscript-analysis-tests.el \
		-l tests/eliscript-version-comparison-tests.el \
		-l tests/bootstrap-tests.el \
		-l tests/eliscript-clean-tests.el \
		-l tests/eliscript-syntax-tests.el \
		-f ert-run-tests-batch-and-exit
ifneq ($(ELISCRIPT_SKIP_EDITOR_TESTS),1)
	$(FULL_EMACS) --batch -Q -L compiler -L editor -L tools -L tools/worker -L tests -l tests/eliscript-mode-tests.el -f ert-run-tests-batch-and-exit
endif
	$(SUITE_STEP) test test-core/bun-files "" -- $(BUN) $(BUN_TEST_RUNNER) ./tests/conformance.test.mjs ./tests/compiler-parity-corpus.test.mjs \
		./tests/stable-compatibility-corpus.test.mjs \
		./tests/public-surface.test.mjs \
		./tests/api-index.test.mjs \
		./tests/pages-site.test.mjs \
		./tests/dogfood-specs.test.mjs \
		./tests/compatibility-rehearsal.test.mjs \
		./tests/onboarding-docs.test.mjs \
		./tests/clean-project-workflow.test.mjs \
		./tests/local-onboarding.test.mjs \
		./tests/test-partition.test.mjs \
		./tests/repository-integrity.test.mjs \
		./tests/repository-integrity-original-selfhosted.test.mjs \
		./tests/platform-capabilities.test.mjs \
		./tests/reader-program-fuzz-acceptance-selfhosted.test.mjs \
		./tests/reader-program-fuzz-runtime-selfhosted.test.mjs \
		./tests/persistent-semantics.test.mjs \
		./tests/project-scale.test.mjs \
		./tests/core-performance-benchmark.test.mjs \
		./tests/performance-acceptance-mode.test.mjs \
		./tests/maturity-progress.test.mjs \
		./tests/diagnostic-corpus.test.mjs \
		./tests/source-debugging-selfhosted.test.mjs \
		./tests/core-acceptance-corpus.test.mjs \
		./tests/repeated-determinism.test.mjs \
		./tests/final-acceptance.test.mjs \
		./tests/final-acceptance-history-selfhosted.test.mjs \
		./tests/retained-soak-refresh.test.mjs \
		./tests/retained-transient-refresh.test.mjs \
		./tests/retained-performance-deferral.test.mjs \
		./tests/bootstrap-seed-batch.test.mjs \
		./tests/seed-symbol-reservation.test.mjs \
		./tests/esm-imports.test.mjs \
		./tests/ci-contract.test.mjs \
		./tests/file-workers-selfhosted.test.mjs \
		./tests/release-readiness-selfhosted.test.mjs \
		./tests/test-resource-supervisor.test.mjs \
		./tests/resource-supervisor-selfhosted.test.mjs \
		./tests/independent-cli-named-selfhosted.test.mjs \
		./tests/local-compatibility-matrix.test.mjs \
		./tests/collection-layout-benchmark.test.mjs \
		./tests/transient-builder-benchmark.test.mjs \
		./tests/bootstrap-symbol.test.mjs ./tests/bootstrap-reader.test.mjs \
		./tests/bootstrap-tools-driver.test.mjs \
		./tests/bootstrap-formatter.test.mjs \
		./tests/bootstrap-expander.test.mjs ./tests/bootstrap-analyzer.test.mjs \
		./tests/bootstrap-ir.test.mjs ./tests/bootstrap-ir-serialization.test.mjs \
		./tests/bootstrap-emitter-selfhosted.test.mjs \
		./tests/compiler-ir-kind.test.mjs \
		./tests/compiler-indent.test.mjs \
		./tests/compiler-locate.test.mjs \
		./tests/compiler-binary-comparison.test.mjs \
		./tests/compiler-js-codegen.test.mjs \
		./tests/compiler-artifact-archive-selfhosted.test.mjs \
		./tests/compiler-source-archive-streaming.test.mjs \
		./tests/compiler-matrix-original-gates-selfhosted.test.mjs \
		./tests/compiler-corpus-arguments.test.mjs \
		./tests/compiler-corpus-f64-replay.test.mjs \
		./tests/compiler-corpus-source-archive.test.mjs \
		./tests/compiler-corpus-tools-artifact-adapters.test.mjs \
		./tests/compiler-matrix-snapshot.test.mjs \
		./tests/compiler-corpus-source-sharing.test.mjs \
		./tests/compiler-metadata-codec-selfhosted.test.mjs \
		./tests/compiler-sha256.test.mjs \
		./tests/compiler-worker-identities.test.mjs \
		./tests/compiler-ir-validation.test.mjs \
		./tests/compiler-ir-session-ingress.test.mjs \
		./tests/bounded-assertions-selfhosted.test.mjs \
		./tests/persistent-literal-fixture-selfhosted.test.mjs \
		./tests/compiler-package-execution-selfhosted.test.mjs \
		./tests/unicode-property-aliases-selfhosted.test.mjs \
		./tests/bootstrap-compiler-fixture-selfhosted.test.mjs \
		./tests/generated-fixture-module-selfhosted.test.mjs \
		./tests/compiler-ir-arity-diagnostics.test.mjs \
		./tests/compiler-corpus-json-patch.test.mjs \
		./tests/compiler-package-session.test.mjs \
		./tests/compiler-session-tools.test.mjs \
		./tests/compiler-session-error-transport.test.mjs \
		./tests/compiler-build-selfhosted.test.mjs \
		./tests/compiler-corpus-host-tool-projection-selfhosted.test.mjs \
		./tests/emitter-tdz-seed-parity-selfhosted.test.mjs \
		./tests/compiler-tools-source-identity.test.mjs \
		./tests/wire-error-report-selfhosted.test.mjs \
		./tests/compiler-corpus-project-entry-selfhosted.test.mjs \
		./tests/compiler-seed-runtime-identity.test.mjs \
		./tests/managed-root-lifetimes-selfhosted.test.mjs \
		./tests/managed-project-initializers-selfhosted.test.mjs \
		./tests/managed-project-prepare-roots.test.mjs \
		./tests/managed-project-zero-imports-selfhosted.test.mjs \
		./tests/wasm-managed-language-intrinsics.test.mjs \
		./tests/wasm-managed-apply.test.mjs \
		./tests/compiler-corpus-exports-selfhosted.test.mjs \
		./tests/compiler-cli-corpus-selfhosted.test.mjs \
		./tests/compiler-core-project-corpus-selfhosted.test.mjs \
		./tests/run-artifact-selfhosted.test.mjs \
		./tests/record-grid-selfhosted.test.mjs \
		./tests/compiler-literal-corpus-selfhosted.test.mjs \
		./tests/compiler-error-transport.test.mjs \
		./tests/direct-wasm-backend.test.mjs \
		./tests/direct-wasm-registration-selfhosted.test.mjs \
		./tests/direct-wasm-error-profile-selfhosted.test.mjs \
		./tests/wasm-memory-runtime.test.mjs \
		./tests/wasm-memory-allocator.test.mjs \
		./tests/wasm-managed-function-description.test.mjs \
		./tests/wasm-memory-cond.test.mjs \
		./tests/wasm-memory-f64-literal.test.mjs \
		./tests/wasm-memory-f64-unary.test.mjs \
		./tests/wasm-memory-static-data.test.mjs \
		./tests/native-memory-data-copy.test.mjs \
		./tests/native-memory-local-addressing.test.mjs \
		./tests/native-binary-chunks.test.mjs \
		./tests/wasm-binary-chunks.test.mjs \
		./tests/compiler-response-events.test.mjs \
		./tests/compiler-owned-build-consumption.test.mjs \
		./tests/compiler-seed-native-fresh.test.mjs \
		./tests/compiler-backend-frontend.test.mjs \
		./tests/wasm-managed-runtime.test.mjs \
		./tests/wasm-managed-temporary-roots.test.mjs \
		./tests/wasm-managed-temporary-root-cleanup.test.mjs \
		./tests/wasm-managed-debug-options.test.mjs \
		./tests/native-memory-debug-options.test.mjs \
		./tests/wasm-managed-tables.test.mjs \
		./tests/wasm-managed-source-collections.test.mjs \
		./tests/wasm-managed-collection-for-each.test.mjs \
		./tests/wasm-managed-control.test.mjs \
		./tests/wasm-managed-persistent-literals.test.mjs \
		./tests/wasm-managed-transient-state.test.mjs \
		./tests/wasm-managed-core-modules.test.mjs \
	./tests/wasm-managed-wire-selfhosted.test.mjs \
	./tests/wasm-managed-sorted-core.test.mjs \
	./tests/wasm-managed-sequence-data.test.mjs \
		./tests/wasm-managed-empty-bindings.test.mjs \
		./tests/wasm-managed-callables.test.mjs \
		./tests/wasm-managed-native-prototype-callables.test.mjs \
		./tests/wasm-managed-realm-lifetime.test.mjs \
		./tests/wasm-managed-exceptions.test.mjs \
		./tests/wasm-managed-catch-destructuring.test.mjs \
		./tests/wasm-managed-symbols.test.mjs \
		./tests/wasm-managed-regexp-split-selfhosted.test.mjs \
		./tests/wasm-managed-array-construction-regressions-selfhosted.test.mjs \
		./tests/wasm-managed-exceptions-browser.test.mjs \
		./tests/wasm-managed-iteration.test.mjs \
		./tests/wasm-managed-primitive-properties.test.mjs \
		./tests/wasm-managed-str.test.mjs \
		./tests/wasm-managed-array-inheritance.test.mjs \
		./tests/wasm-managed-array-prototype-methods.test.mjs \
		./tests/wasm-managed-array-index-storage.test.mjs \
		./tests/wasm-managed-template-string.test.mjs \
		./tests/wasm-managed-variadic-calls.test.mjs \
		./tests/wasm-managed-array-callbacks.test.mjs \
		./tests/wasm-managed-array-splice.test.mjs \
		./tests/wasm-managed-array-sort.test.mjs \
		./tests/wasm-managed-array-text.test.mjs \
		./tests/js-array-text-fast-path.test.mjs \
		./tests/compiler-js-array-text-call.test.mjs \
		./tests/wasm-managed-concat.test.mjs \
		./tests/wasm-managed-typeof.test.mjs \
		./tests/wasm-managed-typeof-paths.test.mjs \
		./tests/backend-cli-isolation.test.mjs \
		./tests/wasm-managed-behavior.test.mjs \
		./tests/wasm-managed-module-bindings.test.mjs \
		./tests/wasm-managed-project-linking.test.mjs \
		./tests/wasm-managed-arithmetic.test.mjs \
		./tests/wasm-managed-operand-conversion.test.mjs \
		./tests/wasm-managed-word.test.mjs \
		./tests/wasm-managed-float64-words.test.mjs \
		./tests/wasm-managed-string-code-unit.test.mjs \
		./tests/wasm-managed-arrays.test.mjs \
		./tests/wasm-managed-objects.test.mjs \
		./tests/wasm-managed-strings.test.mjs \
		./tests/wasm-managed-replacement.test.mjs \
		./tests/wasm-managed-text-constructors.test.mjs \
		./tests/wasm-managed-regexp.test.mjs \
		./tests/wasm-managed-regexp-indices.test.mjs \
		./tests/wasm-managed-regexp-unicode-sets.test.mjs \
		./tests/wasm-managed-regexp-property-data.test.mjs \
		./tests/wasm-managed-regexp-exact.test.mjs \
		./tests/regexp-property-outlining.test.mjs \
		./tests/unicode-property-generation.test.mjs \
		./tests/wasm-managed-builtins.test.mjs \
		./tests/wasm-managed-identity.test.mjs \
		./tests/wasm-managed-host-identity.test.mjs \
		./tests/wasm-managed-project-sharing.test.mjs \
		./tests/wasm-managed-initializer-outlining.test.mjs \
		./tests/native-managed-initializer-outlining.test.mjs \
		./tests/wasm-managed-host-identity-runtime.test.mjs \
		./tests/wasm-managed-host-prototype-flags.test.mjs \
		./tests/wasm-managed-function-properties-runtime.test.mjs \
		./tests/wasm-managed-primitive-own-runtime.test.mjs \
		./tests/wasm-managed-function-properties.test.mjs \
		./tests/wasm-managed-object-integrity.test.mjs \
		./tests/wasm-managed-array-search.test.mjs \
		./tests/wasm-managed-array-construction.test.mjs \
		./tests/wasm-managed-js-cons.test.mjs \
		./tests/wasm-managed-js-cons-fast.test.mjs \
		./tests/wasm-managed-vector-copy.test.mjs \
		./tests/wasm-managed-type-construction.test.mjs \
		./tests/managed-persistent-vector.test.mjs \
		./tests/managed-stdlib-value-json.test.mjs \
		./tests/wasm-managed-object-properties.test.mjs \
		./tests/wasm-managed-reflection-descriptor.test.mjs \
		./tests/wasm-managed-math.test.mjs \
		./tests/wasm-managed-math-transcendental.test.mjs \
		./tests/wasm-managed-json.test.mjs \
		./tests/wasm-managed-json-callbacks.test.mjs \
		./tests/wasm-managed-json-atoms.test.mjs \
		./tests/wasm-managed-gc-batch.test.mjs \
		./tests/wasm-managed-number-conversion.test.mjs \
		./tests/wasm-managed-number-text.test.mjs \
		./tests/wasm-managed-text-format.test.mjs \
		./tests/wasm-managed-primitive-operators.test.mjs \
		./tests/wasm-managed-js-truth.test.mjs \
		./tests/native-backend.test.mjs \
		./tests/native-memory-backend.test.mjs \
		./tests/native-node-memory.test.mjs \
		./tests/native-node-signed-zero.test.mjs \
		./tests/native-memory-long-branches.test.mjs \
		./tests/native-memory-indirect.test.mjs \
		./tests/native-managed-runtime.test.mjs \
		./tests/native-managed-temporary-roots.test.mjs \
		./tests/native-managed-behavior.test.mjs \
		./tests/compiler-reader-character.test.mjs \
		./tests/compiler-source-map-cursor.test.mjs \
		./tests/compiler-portable-predicates.test.mjs \
		./tests/compiler-portable-reader.test.mjs \
		./tests/compiler-seed-negative-zero.test.mjs \
		./tests/compiler-internal-string-order.test.mjs \
		./tests/compiler-portable-emitter.test.mjs \
		./tests/compiler-fragment-combine.test.mjs \
		./tests/compiler-source-map-vlq.test.mjs \
		./tests/compiler-portable-errors.test.mjs \
		./tests/compiler-portable-guards.test.mjs \
		./tests/compiler-js-control-context.test.mjs \
		./tests/bootstrap-compiler.test.mjs ./tests/bootstrap-project.test.mjs \
		./tests/bootstrap-evaluation.test.mjs \
		./tests/watch.test.mjs \
		./tests/loop-recur.test.mjs \
		./tests/macro-generated-names.test.mjs \
		./tests/macro-file-dependencies.test.mjs \
		./tests/boundary-security.test.mjs \
		./tests/worker-runtime.test.mjs \
		./tests/worker-value-codec.test.mjs \
		./tests/worker-value-stream.test.mjs \
		./tests/worker-value-stream-probe.test.mjs \
		./tests/worker-lifecycle-soak.test.mjs \
		./tests/worker-benchmark.test.mjs \
		./tests/emacs-analysis-evidence.test.mjs \
		./tests/stdlib-sequence.test.mjs \
		./tests/stdlib-text.test.mjs ./tests/stdlib-object.test.mjs \
		./tests/markdown-wire.test.mjs ./tests/http-rpc.test.mjs ./tests/wire-compiler.test.mjs \
		./tests/stdlib-bit-selfhosted.test.mjs ./tests/stdlib-function.test.mjs \
		./tests/stdlib-deferred.test.mjs \
		./tests/portable-persistent-list.test.mjs \
		./tests/portable-persistent-map.test.mjs \
		./tests/portable-persistent-set.test.mjs \
		./tests/portable-persistent-vector.test.mjs \
		./tests/persistent-core-exit.test.mjs \
		./tests/portable-value-semantics.test.mjs ./tests/portable-metadata.test.mjs \
		./tests/portable-data-text.test.mjs ./tests/portable-result.test.mjs \
		./tests/portable-json.test.mjs ./tests/portable-numeric.test.mjs \
		./tests/atom.test.mjs ./tests/multimethod.test.mjs \
		./tests/declarative-protocol.test.mjs ./tests/declarative-record.test.mjs \
		./tests/declarative-type.test.mjs \
		./tests/value-dispatch.test.mjs ./tests/multi-arity.test.mjs \
		./tests/local-recursive-functions.test.mjs \
		./tests/persistent-tree-walk.test.mjs \
		./tests/persistent-zipper.test.mjs \
		./tests/persistent-sorted.test.mjs \
		./tests/lazy-sequence.test.mjs ./tests/lazy-chunked-seq.test.mjs \
		./tests/regex.test.mjs \
		./tests/core-expression-forms.test.mjs \
		./tests/interop-js.test.mjs \
		./tests/interop-package.test.mjs \
		./tests/identifier.test.mjs ./tests/metadata.test.mjs \
		./tests/data-text.test.mjs \
		./tests/protocol.test.mjs ./tests/eliscript-protocol-selfhosted.test.mjs \
		./tests/collection-protocol.test.mjs \
		./tests/core-text-object.test.mjs \
		./tests/literal-runtime.test.mjs \
		./tests/language-equality.test.mjs \
		./tests/transducer.test.mjs ./tests/transient.test.mjs \
		./tests/transducer-completion-forward.test.mjs \
		./tests/core-order.test.mjs \
		./tests/core-order-targets.test.mjs \
		./tests/core-set.test.mjs \
		./tests/core-stdlib.test.mjs \
		./tests/persistent-list.test.mjs ./tests/persistent-queue.test.mjs ./tests/persistent-vector.test.mjs ./tests/value-semantics.test.mjs \
		./tests/persistent-map.test.mjs ./tests/persistent-set.test.mjs \
		./tests/collection-array-map.test.mjs ./tests/collection-map-entry.test.mjs \
		./tests/collection-transient-subvec.test.mjs \
		./tests/record.test.mjs ./tests/type.test.mjs \
		./tests/stdlib-seq-data-state.test.mjs ./tests/stdlib-string-regex.test.mjs \
		./tests/stdlib-math-bit.test.mjs ./tests/stdlib-diff-pprint.test.mjs \
		./tests/stdlib-tagged-time-uuid.test.mjs \
		./tests/stdlib-schema.test.mjs ./tests/stdlib-async.test.mjs \
		./tests/stdlib-test-devtools.test.mjs \
		./tests/linter-parity.test.mjs \
		./tests/pure-lisp-script-platform.test.mjs \
		./tests/repl-introspection.test.mjs \
		./tests/build-tree-shaking.test.mjs \
		./tests/script-runner-and-lint.test.mjs \
		./tests/core-syntax.test.mjs \
		./tests/review-repairs.test.mjs
	@set -- ./tests/compiler-session-protocol-selfhosted.test.mjs ./tests/compiler-matrix-selfhosted.test.mjs ./tests/managed-module-graph-selfhosted.test.mjs ./tests/compiler-corpus-managed-adapters-selfhosted.test.mjs \
		./tests/interop-scalar-paths-selfhosted.test.mjs \
		./tests/number-text-node-bridge-selfhosted.test.mjs \
		./tests/compiler-host-scope-selfhosted.test.mjs \
		./tests/managed-host-selfhosted.test.mjs \
		./tests/managed-host-lifecycle-selfhosted.test.mjs \
		./tests/managed-foreign-binding-selfhosted.test.mjs \
		./tests/managed-protocol-dispatch-selfhosted.test.mjs \
		./tests/managed-source-view-refresh-selfhosted.test.mjs \
		./tests/managed-source-view-decode-selfhosted.test.mjs \
		./tests/persistent-zipper-path-selfhosted.test.mjs \
		./tests/compiler-corpus-literal-provider-selfhosted.test.mjs \
		./tests/compiler-corpus-implicit-resources-selfhosted.test.mjs \
		./tests/compiler-corpus-process-selfhosted.test.mjs \
		./tests/compiler-corpus-raw-fixture-observer-selfhosted.test.mjs \
		./tests/compiler-corpus-raw-special-fixtures-selfhosted.test.mjs \
		./tests/compiler-corpus-raw-math-fixture-selfhosted.test.mjs \
		./tests/compiler-corpus-raw-receipts-selfhosted.test.mjs \
		./tests/compiler-corpus-identity-host-selfhosted.test.mjs \
		./tests/wire-http-progress-selfhosted.test.mjs \
		./tests/compiler-package-selfhosted.test.mjs \
		./tests/bootstrap-project-runtime-selfhosted.test.mjs \
		./tests/acceptance-generated-evidence-selfhosted.test.mjs \
		./tests/browser-workflow-selfhosted.test.mjs \
		./tests/project-cli-stdin-selfhosted.test.mjs \
		./tests/compiler-runtime-scan-selfhosted.test.mjs \
		./tests/compiler-corpus-host-completion-selfhosted.test.mjs \
		./tests/final-functional-scope-selfhosted.test.mjs \
		./tests/test-framework-selfhosted.test.mjs \
		./tests/independent-cli-fixture-selfhosted.test.mjs \
		./tests/independent-cli-invocation-selfhosted.test.mjs \
		./tests/wasm-static-snapshot-fixture-selfhosted.test.mjs \
		./tests/managed-fixture-repairs-selfhosted.test.mjs \
		./tests/wire-project-fixture-selfhosted.test.mjs \
		./tests/fixture-environment-selfhosted.test.mjs \
		./tests/standard-library-fixture-selfhosted.test.mjs \
		./tests/managed-capacity-registration-selfhosted.test.mjs \
		./tests/managed-sharing-fixture-selfhosted.test.mjs \
		./tests/array-text-fixture-selfhosted.test.mjs \
		./tests/math-oracle-fixture-selfhosted.test.mjs \
		./tests/initializer-array-fixture-selfhosted.test.mjs \
		./tests/managed-primitive-own-repairs-selfhosted.test.mjs \
		./tests/managed-runtime-extended-selfhosted.test.mjs \
		./tests/math-runtime-selfhosted.test.mjs \
		./tests/unicode-case-selfhosted.test.mjs \
		./tests/unicode-default-selfhosted.test.mjs; \
	ELISCRIPT_TEST_FIXTURE_ROOT="$(CURDIR)" $(SUITE_STEP) test test-core/node-selfhosted "" -- $(NODE) --expose-gc --test --test-concurrency=1 "$$@"
	PATH="$(dir $(shell command -v $(BUN))):$$PATH" $(SUITE_STEP) test test-core/cli-test "" -- ./tests/cli-test.sh
	PATH="$(dir $(shell command -v $(BUN))):$$PATH" $(SUITE_STEP) test test-core/project-cli-test "" -- ./tests/project-cli-test.sh
	PATH="$(dir $(shell command -v $(BUN))):$$PATH" $(SUITE_STEP) test test-core/check-cli-test "" -- ./tests/check-cli-test.sh
	PATH="$(dir $(shell command -v $(BUN))):$$PATH" $(SUITE_STEP) test test-core/format-cli-test "" -- ./tests/format-cli-test.sh
	$(if $(filter test test-pre-bootstrap,$(MAKECMDGOALS)),,@$(SUITE_FINALIZE) test "$(CORE_SUITE_STEPS)")

test-editor:
	$(FULL_EMACS) --batch -Q -L compiler -L editor -L tools -L tools/worker -L tests \
		-l tests/eliscript-mode-tests.el \
		-f ert-run-tests-batch-and-exit

.PHONY: prepare-application-assets
prepare-application-assets: bootstrap-backends
	$(SUITE_PREREQ) test prepare-application-assets/build-browser "" -- $(BUN) run build:browser
	$(SUITE_PREREQ) test prepare-application-assets/build-dogfood-browser prepare-application-assets/build-browser -- $(BUN) run build:dogfood-browser
	$(if $(filter test test-pre-bootstrap test-applications,$(MAKECMDGOALS)),,@$(SUITE_FINALIZE) test "$(APPLICATION_PREREQ_STEPS)")

test-applications: prepare-application-assets
	$(SUITE_STEP) test test-applications/ert prepare-application-assets/build-browser,prepare-application-assets/build-dogfood-browser -- $(FULL_EMACS) --batch -Q -L tools/org -L tests \
		-l tests/eliscript-org-tests.el \
		-f ert-run-tests-batch-and-exit
	$(SUITE_STEP) test test-applications/bun-files prepare-application-assets/build-browser,prepare-application-assets/build-dogfood-browser -- $(BUN) $(BUN_TEST_RUNNER) ./tests/vite-plugin.test.mjs ./tests/org-vite-plugin.test.mjs \
		./tests/dogfood-site.test.mjs ./tests/dogfood-action.test.mjs \
		./tests/dogfood-issues.test.mjs ./tests/dogfood-comments.test.mjs \
		./tests/dogfood-discussions.test.mjs ./tests/dogfood-browser.test.mjs \
		./tests/dogfood-identity.test.mjs ./tests/dogfood-events.test.mjs \
		./tests/dogfood-accessibility.test.mjs ./tests/dogfood-config.test.mjs \
		./tests/dogfood-hybrid.test.mjs ./tests/dogfood-matrix.test.mjs \
		./tests/dogfood-resilience.test.mjs ./tests/dogfood-skip.test.mjs \
		./tests/dogfood-workflow.test.mjs ./tests/browser-matrix.test.mjs \
		./tests/browser-playground.test.mjs ./tests/browser-host.test.mjs \
		./tests/docs-site.test.mjs ./tests/pages-assembly.test.mjs \
		./tests/pages-derived-transports-selfhosted.test.mjs \
		./tests/pages-runtime.test.mjs
	PATH="$(dir $(shell command -v $(BUN))):$$PATH" $(SUITE_STEP) test test-applications/application-cli prepare-application-assets/build-browser,prepare-application-assets/build-dogfood-browser -- ./tests/application-cli-test.sh
	$(if $(filter test test-pre-bootstrap,$(MAKECMDGOALS)),,@$(SUITE_FINALIZE) test "$(APPLICATION_SUITE_STEPS)")

# The browser matrix drives all three engines, so it is its own target: the
# suite above runs one engine and reports rather than requiring a browser to
# be installed. The report is retained as acceptance evidence.
check-browsers: dogfood
	$(BUN) run check:dogfood:browsers

dogfood:
	$(BUN) run dogfood

bootstrap-backends:
ifneq ($(and $(filter 1,$(REUSE_PREPARED_STAGE3)),$(if $(filter bootstrap-release,$(MAKECMDGOALS)),,1)),)
	@test -f tools/testing/file-workers.mjs && \
		test -f tools/ci/render-workflow.mjs && \
		$(NODE) tools/backends/dist/release-cli.mjs verify-prepared-stage3 >/dev/null
else ifneq ($(filter test test-core test-applications check-contracts,$(MAKECMDGOALS)),)
	$(MAKE) bootstrap-release
	$(MAKE) prepare-release-package
else
ifneq ($(BATCH_CLEANED),1)
	EMACS="$(EMACS)" ./bin/eliscript-clean
	EMACS="$(EMACS)" ./bin/eliscript-clean --check --quiet
endif
	ELISCRIPT_JS_RUNTIME="$(ELISCRIPT_JS_RUNTIME)" $(EMACS) --batch -Q -l tools/backends/bootstrap.el --tests
endif

check-contracts: bootstrap-backends
	$(SUITE_STEP) test check-contracts/conformance "" -- $(BUN) tools/conformance/check.mjs
	$(SUITE_STEP) test check-contracts/compatibility-corpus "" -- $(BUN) tools/compatibility/corpus.mjs
	$(SUITE_STEP) test check-contracts/progress "" -- $(BUN) tools/progress/check.mjs
	$(SUITE_STEP) test check-contracts/diagnostics "" -- $(BUN) tools/diagnostics/check.mjs
	$(SUITE_STEP) test check-contracts/parity "" -- $(BUN) tools/parity/check.mjs
	$(SUITE_STEP) test check-contracts/debugging "" -- $(BUN) tools/debugging/check.mjs
ifneq ($(ELISCRIPT_SKIP_RETAINED_ACCEPTANCE),1)
	$(SUITE_STEP) test check-contracts/acceptance-m13-01 "" -- $(BUN) tools/acceptance/check.mjs \
		--verify-run acceptance/runs/m13-01.json \
		--verify-markdown acceptance/runs/m13-01.md
	$(SUITE_STEP) test check-contracts/acceptance-finalize "" -- $(BUN) tools/acceptance/finalize.mjs --verify
	$(SUITE_STEP) test check-contracts/compatibility-matrix "" -- $(BUN) tools/compatibility/matrix.mjs --verify-all
endif
	$(SUITE_STEP) test check-contracts/acceptance-m13-04 "" -- $(BUN) tools/acceptance/repeat.mjs --verify \
		--json-report acceptance/runs/m13-04.json \
		--markdown-report acceptance/runs/m13-04.md
	$(SUITE_STEP) test check-contracts/surface "" -- $(BUN) tools/surface/check.mjs
	$(SUITE_STEP) test check-contracts/generate-api "" -- $(BUN) tools/surface/generate-api.mjs --check
	$(SUITE_STEP) test check-contracts/render-workflow "" -- $(BUN) tools/ci/render-workflow.mjs --check
	$(SUITE_STEP) test check-contracts/documentation "" -- $(BUN) tools/documentation/check.mjs
	$(SUITE_STEP) test check-contracts/onboarding-m13-02 "" -- $(BUN) tools/onboarding/check.mjs \
		--verify-run acceptance/runs/m13-02.json \
		--verify-markdown acceptance/runs/m13-02.md
	$(SUITE_STEP) test check-contracts/rehearse-m13-03 "" -- $(BUN) tools/compatibility/rehearse.mjs \
		--verify-run acceptance/runs/m13-03.json \
		--verify-markdown acceptance/runs/m13-03.md
	$(SUITE_STEP) test check-contracts/integrity "" -- $(BUN) tools/integrity/check.mjs
	$(if $(filter test test-pre-bootstrap test-core,$(MAKECMDGOALS)),,@$(SUITE_FINALIZE) test "$(CONTRACT_SUITE_STEPS)")

byte-compile:
	$(EMACS) --batch -Q --script tools/ci/strict-byte-compile.el -- --scope core

byte-compile-org:
	$(FULL_EMACS) --batch -Q --script tools/ci/strict-byte-compile.el -- --scope org

byte-compile-all: byte-compile byte-compile-org

.PHONY: clean clean-check
clean:
	EMACS="$(EMACS)" ./bin/eliscript-clean

clean-check:
	EMACS="$(EMACS)" ./bin/eliscript-clean --check

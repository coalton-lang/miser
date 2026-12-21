# Optional wasm32 JavaScript backend. The bare Node VM from `make wasm`
# uses neither its C code nor its Lisp modules.
JFFI_VM := $(VM_SRC) src/wasm/jffi.c
JFFI_SRC := src/jffi/core.lisp src/jffi/console.lisp
JFFI_MODULES := build/modules/wasm/jffi.tape build/modules/wasm/jffi-dom.tape

build/modules/wasm/jffi.tape: build/modules/miser-gray.tape $(JFFI_SRC) tools/build-module.lisp
	./build/miser-vm build/miser.mir tools/build-module.lisp $@ $(JFFI_SRC)

build/modules/wasm/jffi-dom.tape: build/modules/wasm/jffi.tape src/jffi/dom.lisp tools/build-module.lisp
	./build/miser-vm build/miser.mir -l $< tools/build-module.lisp $@ src/jffi/dom.lisp

.PHONY: wasm-jffi wasm-web
wasm-jffi: build/miser-jffi.js build/miser-jffi.wasm $(JFFI_MODULES)

# One link produces both files, including on versions of make before 4.3.
build/%-jffi.js build/%-jffi.wasm: $(JFFI_VM) $(VM_HDR) Makefile tools/wasm.mk | build
	$(EMCC) $(WASM_FLAGS) -DMISER_WASM_JFFI $(CFLAGS) $(JFFI_VM) -o build/$*-jffi.js

WEB_JS := src/wasm/suspend.js src/wasm/filesystem.js src/wasm/startup.js
WEB_MODULES := build/modules/miser-gray.tape $(JFFI_MODULES)
WEB_FLAGS := $(WASM_COMMON) -DMISER_WASM_JFFI -DMISER_WEB -sENVIRONMENT=web,worker \
             -sEXPORTED_RUNTIME_METHODS=FS -sASYNCIFY -sASYNCIFY_STACK_SIZE=65536 \
             -sASYNCIFY_IMPORTS=miser_web_file,miser_web_yield

build/web/%.js build/web/%.wasm: $(JFFI_VM) $(VM_HDR) $(WEB_JS) src/wasm/filesystem.h Makefile tools/wasm.mk
	mkdir -p $(@D)
	$(EMCC) $(WEB_FLAGS) $(CFLAGS) $(foreach js,$(WEB_JS),--pre-js $(js)) $(JFFI_VM) -o $(@D)/$*.js

# Install the browser paths and startup hook in a copy of the release world.
build/www/miser/miser.mir: build/miser.mir src/wasm/filesystem.lisp tools/wasm.mk
	mkdir -p $(@D)
	./build/miser-vm --control-stack-size 16 $< -l src/wasm/filesystem.lisp -e \
		'(miser-exe:save-the-world "$@" :exit t :keep-source-locations nil)'

# Publish the manifest with the assets, without relinking the VM.
wasm-web: release-world build/web/miser.js build/web/miser.wasm build/www/miser/miser.mir \
          $(WEB_MODULES) tools/index.html tools/web-assets.cjs
	mkdir -p build/www/js
	cp tools/index.html build/www/
	cp build/web/miser.wasm build/www/js/
	cp $(WEB_MODULES) build/www/miser/
	node tools/web-assets.cjs build/web/miser.js build/www/miser/miser.mir $(WEB_MODULES) > build/www/js/miser.js

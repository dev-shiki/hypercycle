GNO ?= gno
RPC ?= https://rpc.onyx.testnets.gno.land:443

.PHONY: download test test-flow test-realm

download:
	(cd ./r/hypercycle && $(GNO) mod download -remote-overrides "gno.land=$(RPC)")

test:
	$(GNO) test -v ./p/flow ./r/hypercycle

test-flow:
	$(GNO) test -v ./p/flow

test-realm:
	$(GNO) test -v ./r/hypercycle

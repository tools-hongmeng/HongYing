# The local build never downloads dependencies or publishes artifacts.
DEPS_DIR ?= deps
export DEPS_DIR
.NOTPARALLEL:
.PHONY: help doctor audit test test-core test-macos test-bridge test-pipeline test-tools ci build smoke package source clean

help:
	@echo 'make doctor        检查本机编译工具'
	@echo 'make ci            检查环境、审计源码、离线测试、生成源码包'
	@echo 'make audit         仅检查源码清单与隐私'
	@echo 'make test          离线回归，可单跑 test-{core,macos,bridge,pipeline,tools}'
	@echo 'make source        审计并打包源码'
	@echo 'make build         编译并验证 .build/鸿映.app，依赖目录由 DEPS_DIR 指定'
	@echo 'make smoke         复查已构建的应用'
	@echo 'make package       构建应用并验证解压后的 ZIP，产物在 .build/packages/'
	@echo 'make clean         清除 .build/'

doctor:
	@./scripts/doctor.sh

audit:
	@python3 -B tests/audit.py source .

test:
	@./tests/run.sh

test-core test-macos test-bridge test-pipeline test-tools:
	@./tests/run.sh $(@:test-%=%)

ci: doctor audit test source

build:
	@./build.sh "$$DEPS_DIR"

smoke:
	@./tests/smoke.sh .build/鸿映.app

package: build
	@./scripts/package.sh app

source:
	@./scripts/package.sh source

clean:
	@rm -rf -- .build

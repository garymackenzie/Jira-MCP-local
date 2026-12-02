.PHONY: build test smoke app install doctor clean

build:
	swift build

test:
	swift test

smoke: build
	scripts/smoke-test.sh

app:
	scripts/build-app.sh

install:
	./install.sh

doctor: build
	"$$(swift build --show-bin-path)/JiraMCP" doctor

clean:
	rm -rf .build dist

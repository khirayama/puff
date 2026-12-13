APP := build/Build/Products/Release/Puff.app

.PHONY: project build install run clean

project:
	xcodegen generate

build: project
	xcodebuild -project Puff.xcodeproj -scheme Puff -configuration Release \
		-derivedDataPath build -allowProvisioningUpdates -quiet build

install: build
	-osascript -e 'quit app "Puff"'
	rm -rf /Applications/Puff.app
	cp -R $(APP) /Applications/
	open /Applications/Puff.app

run: build
	open $(APP)

clean:
	rm -rf build Puff.xcodeproj

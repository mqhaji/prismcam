.PHONY: format lint build test

PROJECT := -project PrismCam.xcodeproj -scheme PrismCam
SOURCES := PrismCam PrismCamTests

format:
	xcrun swift-format format --in-place --recursive $(SOURCES)

lint:
	xcrun swift-format lint --strict --recursive $(SOURCES)

build:
	xcodebuild $(PROJECT) -destination 'generic/platform=iOS' -configuration Debug CODE_SIGNING_ALLOWED=NO build

test:
	xcodebuild $(PROJECT) -destination 'platform=iOS Simulator,name=iPhone 13 Pro' test

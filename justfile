app := "build/Build/Products/Release/Puff.app"
keychain := env_var("HOME") / "Library/Keychains/login.keychain-db"

# ビルドして /Applications にインストールし、起動する
default: install

# ロックされたキーチェーンを開く（SSH 越しだとコード署名がキーチェーンを開けないため）
unlock:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! security show-keychain-info "{{keychain}}" >/dev/null 2>&1; then
        echo "🔑 キーチェーンがロックされています。Mac のログインパスワードを入力してください"
        security unlock-keychain "{{keychain}}"
    fi

# Xcode プロジェクトを生成する
project:
    xcodegen generate

# Release ビルド（Bundle ID / iCloud コンテナ / この Mac のデバイス登録 / プロファイルは自動で用意される）
build: unlock project
    xcodebuild -project Puff.xcodeproj -scheme Puff -configuration Release \
        -derivedDataPath build -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet build

# /Applications にインストールして起動する
install: build
    -osascript -e 'quit app "Puff"'
    rm -rf /Applications/Puff.app
    cp -R {{app}} /Applications/
    open /Applications/Puff.app
    @echo "✅ Puff をインストールして起動しました"

# 実行中の Puff のログを流す
log:
    /usr/bin/log stream --predicate 'subsystem == "com.khirayama.puff"' --level info

clean:
    rm -rf build Puff.xcodeproj

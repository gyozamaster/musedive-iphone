# MuseDive for iPhone

[![App Storeから無料ダウンロード](https://img.shields.io/badge/App_Store-無料ダウンロード-0D96F6?style=for-the-badge&logo=apple&logoColor=white)](https://apps.apple.com/app/musedive/id6848588987)

> **App Storeで無料公開中！** Xcodeでのビルド不要でiPhoneにそのままインストールできます：[App StoreでMuseDiveをダウンロード](https://apps.apple.com/app/musedive/id6848588987)

[English](README.md) · [必要なもの](#必要なもの) · [クイックスタート](#クイックスタート) · [ファームウェア書き込み](https://notef-neighbor.github.io/musedive-iphone/) · [高速化の測定結果](docs/PERFORMANCE.md)

声で頼むと、MuseがiPhoneの画面を見てアプリを開き、タップや文字入力を行います。初期設定にはMac、操作時には対応ESP32が必要です。

**[Windows用テスト一式 ZIP](https://github.com/notef-neighbor/musedive-iphone/releases/download/ios-v0.1-build7/MuseDive-Windows-test.zip)** · [Unsigned IPA](https://github.com/notef-neighbor/musedive-iphone/releases/download/ios-v0.1-build7/MuseDive-unsigned.ipa) · [SHA-256](https://github.com/notef-neighbor/musedive-iphone/releases/download/ios-v0.1-build7/MuseDive-unsigned.ipa.sha256) · [Windowsからのインストール（実機未検証）](docs/WINDOWS.ja.md)

![AssistiveTouchからMuseを呼び出し、カーソルが配車アプリへ移動する様子](docs/musedive.gif)

*コンセプトデモです。映像は操作の流れを示すために制作したもので、実機録画ではありません。音声での起動にはMuseの通話機能が必要です。[通話の確認方法と制約](#クイックスタート)をご覧ください。*

---

## 最初の動作確認

1. 初期設定を終えたら、ペアリング済みのボードの電源を入れます。MuseDiveで「準備して待機する」→「画面全体を共有」を選びます。
2. 「指示を待っています」と表示されたら、iPhoneの「設定」のトップ画面を開きます。接続済みのMuseから「バッテリー画面を開いて。設定は変えないで」と頼みます。
3. カーソルが「バッテリー」を選び、画面が切り替わったら成功です。確認後はMuseDiveに戻り「停止」を押します。通話を切っただけでは操作の待機が続くことがあります。

## 仕組み

![MuseDive for iPhone の構成](docs/architecture.svg)

1. **見る**　 iPhone 上のアプリが **Muse ガジェット（Pure Swift `Noise_XX_25519_AESGCM_SHA256`）** として直接 Wi-Fi／5G 経由であなたの Muse VM に暗号化接続します。AI から呼ばれた瞬間だけ、`ScreenCaptureKit` から最新フレーム 1 枚（JPEG）＋ Vision OCR 座標を取り出して返します（動画の保存・常時配信は一切しません）。
2. **決める**　 AI エージェント（Muse など）が画像と文字座標を見て、次に押す `(x, y)` 座標や入力したい日本語・絵文字を決めてコマンドを送ります。
3. **触る**　 アプリが BLE 経由で外付け Bluetooth マウス＆キーボード（Cardputer ADV などの ESP32-S3）へ命令を送り、iPhone が物理入力として任意のアプリを操作します。**Cardputer 側には画面データも AI 情報も一切通りません。**

> **実機確認済み（iPhone 14 / iOS 27.2.1）：**
> - Muse 本番環境への Noise XX 直接接続・ツール登録（`phone.screen`, `camera.capture`, `phone.tap`, `phone.type`, `phone.swipe`, `phone.open`, `phone.key`, `phone.home`, `phone.back`, `phone.run`, `device.health`）
> - メモ・設定・App Store 等の実アプリ操作、および空白・漢字・絵文字（例：`Adv Pilotから日本語入力テストです🍊`）を含む日本語入力

---

## 提供している AI ツール一覧（Muse ガジェットコマンド）

| コマンド | 役割 |
|---|---|
| `phone.screen` | 画面の論理サイズ、OCR テキスト＋座標、JPEG 静止画（＋VM へのアップロード）を返す |
| `camera.capture` | Muse Gadget SDK のカメラと同じ形式（`jpeg-base64`）で画面 JPEG を返す |
| `phone.tap` | 任意の論理座標 `(x, y)` または画面ラベルをタップ（ダブルタップ・長押し対応、視覚クローズドループ補正） |
| `phone.type` | `x,y` または `label`（同名のときは `index`）で入力欄を先にタップできます。`enter=true` も同時に指定できます。1 行の ASCII は BLE HID、日本語・絵文字・改行は MuseDive 拡張を試行。未取得の依頼を取り消せた場合か、拡張から挿入前に中止したと応答があった場合だけ `clipboard_hop` に移ります。`committed: true` は入力を確認できた場合のみ。未確認時は再入力の前に欄を確認してください。 |
| `phone.swipe` | 方向指定（`up`/`down`/`left`/`right`）または任意座標のドラッグ／スクロール |
| `phone.open` | Spotlight 経由で任意の iPhone アプリを起動 |
| `phone.key` | 物理キーボードのショートカット送信（`enter`, `backspace`, `cmd+v`, `ctrl+space` 等） |
| `phone.home` / `phone.back` | ホーム画面へ戻る／左端スワイプで 1 画面戻る |
| `phone.run` | 複数ステップの `ADVPILOT 1` プランを実行し、最後の画面の `texts` と `settled` を返す。確かめきれなかった時は `plan not verified (<理由>) at step <n> of <全体>` のエラー文も返す |
| `device.health` / `device.guide` | 接続・キャリブレーション状態の報告／AI 向け操作ガイド返却 |

`phone.tap`・`key`・`swipe`・`back`・`open`・`home` は操作後の文字と座標（`texts`）、静止したか（`settled`）、比較できた場合は画面の変化（`screen_changed`。ステータスバー・ホームバー、隅に戻したポインタ、バナーを隠している間は上端を除く）を返します。静止だけでは操作の成功は分かりません。新しいフレームを最大 0.6 秒待ち、動きがあれば 0.25 秒静止するまで操作後最大 2.5 秒待ちます。文字カーソルの点滅（幅 3 マス・高さ 18 マス以内の変化）は動きに数えません。点滅を見たコマンドで、前後の差がその形だけの時は、`screen_changed` を返しません（カーソルだけか、細い文字の削除や改行かを見分けられないため）。点滅は、ポインタが止まっている間に、カーソルの形の差が出て消えた時だけ分かります。ポインタを動かすコマンドでは見逃すことが多く、その時はカーソルの差も変化に数えます。プランで静止を確認済みならその状態を使います。`phone.tap` の `wait_s` を指定した場合は固定待ち（0.1〜5 秒）です。

入力と画面取得は受付順に実行します。待てる時間はコマンドごとに、Muse の待ち時間からそのコマンドの最長の実行時間を引いた残り（1〜20 秒）で、過ぎた依頼や Muse との接続が切れた時に並んでいた依頼は実行しません。`device.health` は待ちません。`phone.screen` は JPEG 作成後に転送と文字読み取りを並行し、両方を待って返します。文字だけを再取得する場合は `include_image=false, upload=false` で画像処理を省けます。`camera.capture` は文字を読み取りません。同じ共有セッションでフレーム時刻が一致した場合だけ、端末内にある直近 1 枚分の文字と濃淡を再利用します。

ライブアクティビティの結果バナーが残る間、画面上端 19% に触れる座標操作、戻る、アプリ起動、ホーム、入力、プラン実行はバナーが消えるまで待ちます。ほかの操作では、上端に中心がある文字をラベル検索と返答から除き、`top_hidden: true` を付けます。押したいラベルがその帯の中にしか無い時は、バナーが消えるまで待ってから押します。JPEG にはバナーも写ります。

---

## 必要なもの

- **iPhone**（iOS 27 以降・確認機: iPhone 14 / iOS 27.2.1）
- **BLE が使える ESP32 ボード**（Cardputer ADV・スタックチャンなど。MuseDive のファーム〈BLE マウス＋キーボードと AdvLink〉を入れ、iPhone と Bluetooth ペアリング済み。アプリは AdvLink のサービスで探すので、ボードの名前は問いません）
  - ファームは **ブラウザから書き込めます**: <https://notef-neighbor.github.io/musedive-iphone/>（パソコンの Chrome か Edge。ESP32-S3・C3・C6・初代 ESP32 に対応。試した基板は M5Stack CoreS3、目安は Seeed XIAO ESP32S3）
- **Muse アカウント ＆ SDK トークン**（[gadgets.muse.ai](https://gadgets.muse.ai/settings/sdk-tokens) で `mgst_...` を発行。トークンは各自で取り、[Gadget SDK Terms](https://gadgets.muse.ai/sdk-terms) の範囲〈個人・非商用など〉で使ってください）
- **Mac + Xcode**（初回ビルド・転送・ワンタイム BLE ペアリング用。運用時は不要）

---

## iPhone 側の初期設定

アプリの「はじめの設定」は、①ボード → ②AssistiveTouch → ③Muse → ④マイク・知らせ・ライブアクティビティ → ⑤丸ボタン → ⑥キーボード の順です。①と②が済むと **「MuseDive にまかせる」** を押せます。押すと、ボード・画面の共有・ポインタを用意してから、MuseDive が iPhone を自分で操作して次を設定し、最後に MuseDive に戻ります（済んでいるものは飛ばします）。

1. 設定 › アプリ › MuseDive › キーボード で「MuseDive」と「フルアクセスを許可」をオン（確認が出たら「許可」）
2. ライブアクティビティがオフならオン
3. MuseDive の画面のショートカットのボタンから、ショートカット App の MuseDive のページを開き、「話しかける」タイルのアイコンを長押し › 「新規ショートカット」
4. 設定 › アクセシビリティ › タッチ › AssistiveTouch › シングルタップ に、そのショートカットを割り当てる（AssistiveTouch のスイッチ自体には触りません）

実行中は iPhone のロックを解除して縦向きにし、画面に触れずに待ちます。できなかった作業は、その場で手順が出ます。手でする場合は下の表のとおりです。

| 設定 | 値 | 理由 |
|---|---|---|
| アクセシビリティ → タッチ → AssistiveTouch | オン | Bluetooth マウスのポインタ表示 |
| Bluetooth | MuseDive のファームを入れた ESP32 ボード（`CardputerAdv …`・`StackChan …` など）接続済み | マウス・キーボードとして操作 |
| AssistiveTouch → 滞留コントロール | オフ | 誤タップ防止 |
| 画面の向き | 縦向き | 現在は縦向き対応 |
| 自動ロック | 長め（またはなし） | 待機中のロックによる共有停止を防ぐ |
| （推奨）設定 → アプリ → MuseDive → キーボード | `MuseDive` と「フルアクセスを許可」をオン | 日本語・絵文字をアプリ切替ゼロで直接入力 |
| （任意）各アプリ → ほかの App からペースト | 許可 | `clipboard_hop` フォールバック時の確認バナーを省略 |

---

## クイックスタート

### 1. ビルド＆iPhone へインストール
`Config/local.env.example` を `Config/local.env` にコピーして自分の Team ID / Device UDID（必要なら Bundle ID）を設定します（`Config/local.env` は `.gitignore` 済み）：

```bash
cp -n Config/local.env.example Config/local.env
bash Scripts/device.sh build && bash Scripts/device.sh install
```

### 2. 初回の Muse ペアリング（1 回だけ）
iOS では同一端末内の 2 アプリ間で BLE ペアリングできないため、初回のみ Mac（または別端末）の BLE で `mgst_...` トークンを使ってペアリング鍵を取得し、iPhone のキーチェーンへ取り込みます：

```bash
# 1) Mac から一時的に BLE アドバタイズ（Muse Gadget SDK の PR #702〈未マージ〉と同じ名前 MG-mac）
bash Scripts/muse-pair.sh --token-file /path/to/sdk-token --out Config/muse-pairing.json
#    → 別スマホ（Android 等）または Muse アプリの
#      Settings > Devices > Developer mode > Allow community devices > + > MG-mac で追加

# 2) 取得した鍵（0600, .gitignore 済み）を iPhone へ配置（次回起動時に Keychain へ自動取り込み＆キャッシュ削除）
bash Scripts/device.sh muse-stage Config/muse-pairing.json
```

> **注意（macOS と同一 iCloud の iPhone 間の BLE 干渉）：** iPhone と Mac 間に Apple の隠し CloudPaired 鍵が残っている場合、iPhone の Muse アプリからの BLE 接続が 0.7 秒で切れることがあります。別端末（Android 等）の Muse アプリから `MG-mac` を追加するとそのまま通ります。

「Muse とつなぐ」の「Muse の通話が使えるか確かめる」は、音声や画面を送らずにリアルタイム通話を一度だけ試します。ほかの端末で Muse と通話中だと、その通話は切れます。受付後は最長35秒待ち、通話が始まったらすぐに切ります。2026-12-16 時点では、コミュニティ製ガジェットからの通話は [Muse Gadget SDK の報告 #310](https://github.com/facebookincubator/muse-gadget-sdk/issues/310) で HTTP 404（`not_found`）となっています。

### 3. 実行（以降は Mac 不要！）
初回は「はじめの設定」で6項目を確認できます。あとから「くわしく」→「はじめの設定」で開き直せます。

1. BLE HID 基板の電源を入れる
2. iPhone でアプリを開き **「準備して待機する」** をタップ → **「画面全体を共有」** を選択してシートを閉じる（初回は通知の許可を聞かれます。Muse の操作が終わった知らせに使います）
3. ホームに「指示を待っています」と出たら、「くわしく」から Muse の接続状態を確認できます。
4. 任意の端末の **Muse** から「iPhone でメモを開いて『こんにちは🍊』と書いて」「LINE を開いて…」と話しかける！

### 4. iPhone だけで、ボタン 1 つで話しかける
Muse 連携とマイクの許可を済ませ、MuseDive のライブアクティビティをオンにします。
ショートカットは「はじめの設定」の「MuseDive にまかせる」で作れます。手で作る時は、ショートカット App で ライブラリ › App › MuseDive を開き、「話しかける」タイルのアイコン（名前ではなく）を長押しして「新規ショートカット」を選びます（または ＋ › 「Muse」で検索 › **「Muse に話しかける」** だけを入れます）。
このアクションには「実行時に開く」（Open When Run）のスイッチがありません。「もし」（If）や「App を開く」（Open App）も不要です。
以前からこのアクションだけを登録している場合は、そのまま使えます。
設定 → アクセシビリティ → タッチ → AssistiveTouch → シングルタップに、そのショートカットを割り当てます。

1. 操作したいアプリで丸ボタンを押します。共有とポインタ調整が有効ならそのまま手順 2 へ。共有停止中は MuseDive が自動で開きます。「準備して待機する」は不要です。
   - 丸ボタンからの起動時は、保存済みの調整がなければ確認シートを開く前にアプリ内でポインタを調整します。縦向きでボードがつながり、共有ボタンの位置が確認済みなら、自動で共有を開始します。英語表示の iPhone 14（iOS 27.2.1、390 × 844 pt、標準文字サイズ、太字オフ）は位置を登録済みです。合図まで画面に触れずに待ちます。
   - 未登録の表示条件では、会話画面とライブアクティビティの案内に従い、初回は **Share Entire Screen（画面全体を共有）** を手でタップします。シートを閉じるまで待ってください。許可後に **Stop Sharing（共有を停止）** を端末内で異なる2フレームから同じ位置に認識できれば、その位置を記録します。次回から同じ機種・OS ビルド・画面寸法と倍率・優先言語・文字サイズ・太字設定で使えます。表示条件ごとに保存するので、以前の設定に戻した場合も使えます。
   - 自動登録は英語・日本語の停止表示が対象です。認識が不安定な場合や位置が範囲外なら次回も手動です。記録した位置で押しても共有が始まらなければ、その位置は消して次の手動許可で記録し直します。許可前後の位置の一致を実機で確認したのは上記の iPhone 14 の条件のみです。開発用 Mac から[許可ボタンを直接計測](Automation/README.md#共有ボタンの計測)することもできます。画面サイズを変えた場合はポインタも再調整します。
   - 共有前はアプリからシートの文字や位置を取得できません。選択待ちと非アクティブへの遷移を確認して登録位置を 1 回押します。割り込みやレイアウト変更による誤操作の可能性があります。
   - 手で共有した場合も、停止ボタンを端末内で認識できればシートを閉じます。**Stop Sharing（共有を停止）** が残ればシートの外をタップします。
   - この最初の 1 回は、元のアプリへ戻らず MuseDive の画面のまま聞き取ります（ホーム画面から押した時は、下端のスワイプではホームへ戻れないため）。「〇〇を開いて」のように頼めば Muse がそこから操作します。
2. 開始音のあと **「話してください」** が出たら話します。話し終わると自動送信します。途中でも、もう一度押すとそこで送信します。
3. 終了音のあと「送信中」、聞き取り結果が届くと「考えています」、返事が届くと「答えています」に変わり、日本語で読み上げます。準備中・送信中・「考えています」・「答えています」の時に押すと会話をやめます。送信済みの指示は取り消せません。
4. 読み上げ後も共有と待機が続きます。共有停止中に押して自動で共有を始めた時も、途中で失敗した時も同じです。次からは丸ボタンでその場で話せます。共有を終えるには MuseDive の「止める」を押します。

手動での共有を待っているときも、丸ボタンをもう一度押すと準備を中止します。ポインタ調整やシート操作のためにボードが入力を送っている間だけ、誤作動を避けるため丸ボタンの押下を無視します。確認画面が開かない場合は約 1 秒でお知らせします。

待機中にボードが切れても、共有表示は続きます。実行中の手順と未実行の基板の指示を止め、再接続後は新しい指示を待ちます。共有を終えるには「止める」を押してください。設定した待機時間と iOS 側の共有停止は引き続き有効です。

ホームやほかのアプリでは聞き取り開始時と、会話ができなかった時にバナーを出します。
最後の操作のあとに Muse が答え、2.5 秒間次の操作がなければ、その答えを「Muse」の知らせとして出します（パスワードで止まった、なども Muse の言葉のまま伝わります。長い答えは 140 字で切ります）。答えが無い時は「できたよ ✓」または「とまったよ ✕」です。MuseDive が前面なら、画面上部に 3 秒間表示し、振動と短い音で知らせます。Muse が読み上げている間も結果を表示し、通知音は鳴らしません。
ほかのアプリを使っているときはライブアクティビティのバナーで知らせ、会話が終わってもバナーを出した時点から約 8 秒間は結果を残します。ライブアクティビティが使えなければ通知、通知も使えなければ短い音で知らせます。消音モードでは鳴りません。
Muse が画面を操作している間は、その操作のタップで丸ボタンが反応しても新しい会話を始めません。
音・振動・バナーは iOS の設定や集中モードに左右されます。ロック画面と Dynamic Island でも状態を確認できます。
ライブアクティビティが開始できないときは裏で録音しません。MuseDive のホームで顔に触れても話せます。
声は Muse にだけ送り、iPhone にも保存しません。

### 5. 浮かぶ Agent（Agent フリック専用の常駐ボタン）
> **2026-12-16 から一旦お休みしています。** 小窓から話しかけられなくなったため、ホームの「アバターを出す」と
> ショートカットの候補から外しました（`AgentBubble.offered`）。ショートカット「Muse のアバターを出す」を割り当て済みなら、押すと MuseDive が開くだけです。
アプリの **「アバターを出す」** を押します。準備（BLE HID 基板・画面共有・ポインタ）が済むと、Agent の顔が
**ピクチャ・イン・ピクチャの小窓** になり、ホーム画面やほかのアプリの上に残ります
（iOS では、ほかのアプリの上に出せるのはこの小窓だけです。AssistiveTouch のボタンはアプリから変えられません）。
- ショートカット **「Muse のアバターを出す」** を AssistiveTouch のボタンに割り当てられます。小窓が出ていない時は MuseDive を開いて表示し、表示中は今の画面のまま小窓の ⏸ と同じ操作ができます。
- 小窓をタップすると出る **⏸** を押して話しかけ、もう一度押すと送ります（話し終われば自動でも送ります）。答えている間の ⏸ は「止める」です。操作ボタンは数秒で消え、顔と字幕が見えます
- 小窓のピクセル絵とランプで状態がわかります。目を閉じて消灯していれば準備前、紫は待機、水色は聞き取り、ピンクは考え中、オレンジは操作中、緑で口が動く時は返答中です。操作が終わると成功はハート、失敗は赤で知らせます。
- 小窓は画面の端へ寄せると隠れます。Agent のポインタが小窓に重なると押せないため、端へ寄せておくのがおすすめです
- 小窓には決まった短い言葉だけを出します（返事の文字を出すと、画面を読む MuseDive がそれをボタンと読み違えるため）
- ポインタを探して動かしている間は、小窓の絵を止めます（動く絵があると、画面の見比べでポインタを見失うため）
- 出している間はマイクが開いたままです（画面上部のオレンジの点）。✕ で閉じるとマイクも閉じます

AssistiveTouch はマウスのポインタに必要です（iPhone では AssistiveTouch がオンの時だけマウスが動きます）。
ショートカットのオートメーション「Bluetooth 機器がつながったら AssistiveTouch をオン」を作っておくと、つなぐたびに自動でオンになります。

---

## テスト

Mac 上での構文・型検査（iOS SDK `-typecheck`）＋ `Sources/Core` 単体テスト（15 スイート・1,800 以上のチェック）：

```bash
bash Scripts/test.sh
```

実機 UI テスト（iPhone を USB 接続した状態）：

```bash
bash Scripts/device.sh uitest PilotUITests/testCheckMuse
bash Scripts/device.sh uitest PilotUITests/testPrepareAndClickTest
```

---

## ロードマップ

- [ ] **フリックから MuseDive への自動切り替えと復帰（実機未確認）**。手動で MuseDive を選択した状態では入力実績あり。自動では Ctrl+Space と地球儀メニューを試します。入力後、拡張が表示中なら、同じ欄で入力を確認できたかどうかに関係なく次のキーボードへの切り替えを要求します。元のキーボードへの復帰は保証されません。
- [x] **M5Stack スタックチャン（CoreS3 Edition）Muse ガジェット＋BLE HID 統合ファームウェア（[Firmware/advpilot-fw](Firmware/advpilot-fw/README.md)）：** 16 MB Flash / 8 MB PSRAM を活かし、スタックチャンの顔・声・首振りサーボ・RGB LED・バッテリー表示と iPhone 用 BLE HID マウス／キーボードを 1 台に統合（ESP-IDF v6.0.3 ビルド済み、実機書き込み待ち）
- [ ] **実機検証（iPhone でのカスタムキーボード拡張＆スタックチャン実機書き込み）**
- [ ] **小型 ESP32-S3（XIAO / AtomS3）対応ドキュメント整備**
- [x] アプリの名前を MuseDive for iPhone に変更（ホーム画面・設定・キーボードの一覧では MuseDive）。Muse での登録名は Adv Pilot iPhone のままです。

---

## 安全とセキュリティ

使う前に知っておいてほしい既知のリスクです。報告の窓口は [SECURITY.md](SECURITY.md)。

- **待機中は、AI がいつでも iPhone を操作します。** 待機（既定は「止めるまで」）の間は、話しかけていない時でも、Muse（ほかの端末の Muse アプリやスタックチャンを含む）・連携サービス・ボードからの指示で画面を読み、操作します。使わない時は「止める」で待機を終え、要らない経路はアプリの「Muse からの指示を受ける」「連携サービスからの指示を受ける」「ボードからの指示を受ける」をオフにしてください。
- **送信・支払い・削除も断りません。** 今のアプリには、これらの操作を断る仕組みがありません（`Sources/Core/PilotPlan.swift` の `SafetyPolicy` の一覧は空）。AI の操作を止めるには、MuseDive を開いて「止める」を押してください。丸ボタンで止まるのは会話（聞き取り・読み上げ）だけで、AI への指示による操作は続きます。
- **画面の文字が AI への指示として働くことがあります（プロンプトインジェクション）。** Web ページやメッセージの文を、AI が指示と取り違えるおそれがあります。
- **Muse のクラウドへ送られるもの:** AI に頼まれた時の画面の静止画（JPEG）と読み取った文字、操作のたびに操作後の画面の文字、話しかけた声。画面の静止画は Muse の VM に `gadget-data/iphone-screen.jpg` として保存され、新しい画面の画像（`phone.screen`）で上書きされるまで残ります。スタックチャン版のファームでは、本体のカメラの画像も AI の命令で送られます（撮る時の合図はありません）。
- **キーボード連携に認証がありません:** アプリとキーボード拡張は iPhone の中の `127.0.0.1:47821` でやり取りします。待機中は、同じ iPhone のほかのアプリが、AI がこれから入力する文字を読み取ったり横取りしたりできます。待機していない時に MuseDive キーボードを出すと、同じ番号で待ち受けるほかのアプリの文字が入力されるおそれがあります。
- **基板の登録とつなぎ先:** advpilot-fw は、まだ電話が登録されていない時、最初にペアリングした電話を「操作してよい電話」として登録します。Manina 版のファームは、電源を入れてから 3 分間はどの電話でもペアリングして操作の送り先になれます。アプリは、Adv 用のサービスを出している基板（名前が合うもの、または名前が無いもの）のうち、探し直すたびに最初に見つけた 1 台につなぎます。周りに他人の基板がある所で、電源を入れたりつなぎ直したりしないでください。
- **クリップボード:** 日本語などをクリップボード経由で入力した時、打った文字がクリップボードに残ります。
- **USB シリアル:** Manina 版のファームでは、打った文字が Cardputer の USB シリアルにも出ます。秘密の文字は打たせないでください。
- **画面共有の許可の自動操作:** 共有の確認画面の許可をボードで押す機能は、自分の端末で、自分で始めた時のためのものです。
- **秘密の扱い:** 秘密鍵やトークン（`Config/local.env`、`Config/muse-pairing.json`）はコミットしないでください。

---

## クレジット・免責事項

- **ライセンス:** Apache License 2.0（[LICENSE](LICENSE)）。著作権と第三者の表記は [NOTICE](NOTICE) と [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
- **元にしたコード・互換プロトコル:**
  - Meta Platforms, Inc. [Muse Gadget SDK](https://github.com/facebookincubator/muse-gadget-sdk)（Apache-2.0）— Community Pairing v5・Noise XX・Link Control の Python 実装を Swift に移植（`Sources/Core/MusePairing.swift`・`MuseNoise.swift`、`Sources/Device/MuseBridge.swift`、`Scripts/muse-pair.swift`）。テストベクター、ファームのパーティション表、SDK へのパッチも SDK 由来です。標準アバターの描画本体（`muse_pixel.c`）はリポジトリに入れず、ビルドの前に `Scripts/fetch-muse-pixel.sh` で SDK から取ってきます（[ThirdParty/MusePixel](ThirdParty/MusePixel/README.md)、[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)）
  - Based on ESP32 iPhone Agent by Henry Yuan — [esp32-iphone-agent](https://github.com/onehumanbeing/esp32-iphone-agent)（MIT License）。画面共有の受け口の一部（`Sources/Device/ScreenFeed.swift`）を移植し、BLE HID ブリッジの通信の約束と iOS のジェスチャー操作の手法を参考にしています
  - Apple ScreenCaptureKit / Vision Framework
- **非公式プロジェクト:** 本プロジェクトは Meta Platforms, Inc.、Apple Inc.、M5Stack、Stack-chan の作者（[stack-chan/stack-chan](https://github.com/stack-chan/stack-chan)）とは無関係の、独立したコミュニティ製オープンソースプロジェクトで、承認も受けていません。「Muse」「iPhone」「Cardputer」「M5Stack」「Stack-chan」等は各社・各作者の商標です。
- **Muse・スタックチャン版のファーム（`Firmware/advpilot-fw/`）のバイナリは配布しません。** 各自がソースからビルドしてください。`Firmware/musedive-hid/` のファームは `LICENSES/` を付けて配れます（理由は [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)）。

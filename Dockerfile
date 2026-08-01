# syntax=docker/dockerfile:1
# =============================================================================
#  fqueue (com.google.code:fqueue:0.1.3-release) ビルド/テスト検証用イメージ
#  対象: https://github.com/sunli1223/fqueue  (master, 単一モジュール, packaging=jar)
#
#  ---- ベースイメージ選定理由（pom.xml / ソース実測に基づく） ----------------
#  (1) JDK 8 が事実上の必須要件。理由は 2 つ。
#      a. src/main/java/com/google/code/fqueue/util/MappedByteBufferUtil.java が
#         `sun.misc.Cleaner` を完全修飾名で直接参照している。この型は JDK 9 で
#         jdk.internal.ref.Cleaner へ移動し sun.misc からは削除されたため、
#         JDK 9+ の javac では "package sun.misc does not exist" でコンパイル不能。
#         （--add-exports でも復活しない＝クラス自体が存在しない）
#      b. pom.xml の maven-compiler-plugin が <source>1.6</source><target>1.6</target>。
#         javac は JDK 11 以降 source/target 6 のサポートを削除済み。
#         → 8 以下でしかそのままビルドできない（JDK 8 では警告付きで通る）。
#  (2) OS は EOL 回避を優先。旧来の `maven:3.x-jdk-8` は Debian buster/stretch
#      ベースで、これらは既に archive.debian.org 送りのため apt-get update が
#      404 になる。Eclipse Temurin 版 (`maven:3.9-eclipse-temurin-8`) は現在
#      Ubuntu 24.04 Noble ベースで、apt リポジトリが生きている。
#      → `maven:3.9-eclipse-temurin-8` を採用。
#  (3) Maven は 3.9 系（イメージ同梱）。ただし pom.xml が **HTTP** の
#      jboss リポジトリを宣言しており、Maven 3.8.1+ の maven-default-http-blocker
#      に引っかかる。下記 settings.xml で当該リポジトリ id を Maven Central(HTTPS)
#      へ mirror することで無効化する（全依存は Central に存在するため問題なし）。
#
#  再現性を厳格にしたい場合は floating tag ではなく現行の具体タグを固定する:
#      FROM maven:3.9.16-eclipse-temurin-8-noble
# =============================================================================
FROM maven:3.9-eclipse-temurin-8

# ソース中に日本語/中国語コメント・テスト出力があるため UTF-8 ロケールを固定
# （pom.xml も <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>）
ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    MAVEN_OPTS="-Xmx1g -Dfile.encoding=UTF-8" \
    TZ=Asia/Tokyo

# ---- OS パッケージ ----------------------------------------------------------
#  procps : run.sh の `ps -ef` が必要（サーバ起動/停止の動作確認用）
#  netcat : memcached プロトコルの疎通確認用（任意）
#  ※ 万一ベースの apt ミラーが落ちている/アーカイブ化された場合は、下の
#    コメントアウト行のように sources を切り替えてから apt-get update する。
# RUN sed -i -e 's|http://archive.ubuntu.com/ubuntu|http://old-releases.ubuntu.com/ubuntu|g' \
#            -e 's|http://security.ubuntu.com/ubuntu|http://old-releases.ubuntu.com/ubuntu|g' \
#            /etc/apt/sources.list /etc/apt/sources.list.d/* 2>/dev/null || true
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      procps \
      netcat-openbsd \
      tzdata \
 && rm -rf /var/lib/apt/lists/*

# ---- Maven グローバル設定 ---------------------------------------------------
#  - localRepository を /opt/m2repo に置く（後で 777 にするので `--user` 指定で
#    非 root 実行してもキャッシュを共有できる＝ホスト側に root 所有物を作らない）
#  - pom.xml の `repository.jboss.org` (http://) を Central(HTTPS) へ mirror。
#    これで Maven 3.8.1+ の HTTP ブロッカーに触れず、平文通信も発生しない。
RUN mkdir -p /opt/m2repo && cat > /usr/share/maven/conf/settings.xml <<'EOF'
<settings xmlns="http://maven.apache.org/SETTINGS/1.0.0">
  <localRepository>/opt/m2repo</localRepository>
  <interactiveMode>false</interactiveMode>
  <mirrors>
    <!-- pom.xml が宣言する平文 HTTP リポジトリを HTTPS の Central に置換 -->
    <mirror>
      <id>jboss-to-central-https</id>
      <mirrorOf>repository.jboss.org</mirrorOf>
      <name>Maven Central over HTTPS (replaces insecure JBoss repo)</name>
      <url>https://repo.maven.apache.org/maven2</url>
    </mirror>
  </mirrors>
</settings>
EOF

# ---- 依存関係の事前キャッシュ（ビルド時のみ一時 COPY、直後に破棄） ---------
#  実行時のソースは -v マウント前提なので、ここで COPY したものはキャッシュ
#  ウォームアップ専用。取得結果は /opt/m2repo に残り、一時ツリーは削除する。
#  go-offline だけだと 2010 年代の古いプラグイン群を取り切れないことがあるため、
#  test-compile / package も一度回して surefire・assembly まで引き込む。
#  （ここでの失敗はイメージビルドを止めない：警告のみ）
COPY . /tmp/fqueue-original
RUN cd /tmp/fqueue-original \
 && { mvn -B -ntp dependency:go-offline          || echo "WARN: go-offline incomplete"; } \
 && { mvn -B -ntp test-compile                   || echo "WARN: test-compile failed at cache stage"; } \
 && { mvn -B -ntp -DskipTests package            || echo "WARN: package failed at cache stage"; } \
 && cd / && rm -rf /tmp/fqueue-original \
 && chmod -R a+rwX /opt/m2repo

# ---- 実行時設定 -------------------------------------------------------------
#  WORKDIR はコンテナ内固定パス。ホストのディレクトリ構成には依存しない。
#  重要: Config.java / TestFqueueServer が `config/config.properties` および
#  `config/log4j.properties` を **カレントディレクトリ相対** で読むため、
#  マウント先は必ずプロジェクトルート（= /workspace）にすること。
WORKDIR /workspace

# 公式 maven イメージの ENTRYPOINT ラッパを外して `docker run <img> <cmd>` を素直に
ENTRYPOINT []
CMD ["mvn", "-B", "-ntp", "test"]

# =============================================================================
#  検証コマンド例
# =============================================================================
#  # ---- ビルド（ソースツリー直下で実行）----
#  docker build -t fqueue-build:jdk8 .
#
#  # ---- テスト実行（ソースはマウント、ビルド成果物はホスト側 target/ に出る）----
#  docker run --rm \
#    -v "$PWD":/workspace \
#    fqueue-build:jdk8 \
#    mvn -B -ntp clean test
#
#  # ---- ホスト側ファイルを root 所有にしたくない場合（推奨）----
#  docker run --rm -u "$(id -u):$(id -g)" \
#    -v "$PWD":/workspace \
#    fqueue-build:jdk8 \
#    mvn -B -ntp clean test
#
#  # ---- 完全オフライン再現性チェック（キャッシュが十分か確認）----
#  docker run --rm --network none \
#    -v "$PWD":/workspace \
#    fqueue-build:jdk8 \
#    mvn -B -o clean test
#
#  # ---- パッケージング（target/fqueue-0.1.3-release.tar.gz を生成）----
#  docker run --rm -v "$PWD":/workspace fqueue-build:jdk8 \
#    mvn -B -ntp clean package
#  #   assembly が邪魔なときは -Dassembly.skipAssembly=true を付ける
#
#  # ---- 対話シェルで試行錯誤 ----
#  docker run --rm -it -v "$PWD":/workspace fqueue-build:jdk8 bash
#
#  # ---- サーバ起動スモークテスト（config/config.properties の port=12000）----
#  docker run --rm -p 12000:12000 -v "$PWD":/workspace fqueue-build:jdk8 sh -c '\
#    mvn -B -ntp -q dependency:build-classpath -Dmdep.outputFile=/tmp/cp.txt && \
#    java -cp "target/classes:$(cat /tmp/cp.txt):config" \
#         com.google.code.fqueue.memcached.StartServer'
#  #   別端末から:  printf "set key_abc 0 0 3\r\nabc\r\n" | nc localhost 12000
# =============================================================================
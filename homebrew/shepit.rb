# Shepit's Homebrew formula: the source of the one in best-username/homebrew-tap, where
# .github/workflows/homebrew.yml copies it with the release's url and sha256 (AGENTS.md → Homebrew).
class Shepit < Formula
  desc "Menu-bar call recorder: records, transcribes on the Mac and writes a summary"
  homepage "https://github.com/best-username/shepit"
  url "https://github.com/best-username/shepit/archive/refs/tags/v0.5.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  license "MIT"
  head "https://github.com/best-username/shepit.git", branch: "main"

  depends_on "cmake" => :build
  depends_on arch: :arm64
  depends_on "jq"
  depends_on macos: :sequoia
  depends_on "uv"
  depends_on "whisper.cpp"

  # LocalVQE (echo removal in clean.py) at the commit localvqe.sh pins, with its ggml submodule.
  resource "localvqe" do
    url "https://github.com/localai-org/LocalVQE/archive/f53063c9eb2a85f96479867d1dd911dc3bf6319b.tar.gz"
    sha256 "2b2cc18ddfcf1d5b49f503ab0f066ea045a6624f212be96535a936476cd62a8b"
  end

  resource "ggml" do
    url "https://github.com/ggml-org/ggml/archive/c044a8eeae2591faa0950c8b5e514cbc4bbfc4ca.tar.gz"
    sha256 "d5bdf6f42a60368ee6a73076492a880d66f9e4435bffc82992ea6dd28b70bb0d"
  end

  resource "localvqe-model" do
    url "https://huggingface.co/LocalAI-io/LocalVQE/resolve/29ca38495cba9d6393a92a4dd890f28dd81f758d/localvqe-v1.4-aec-200K-f32.gguf"
    sha256 "b6e43138588a83bfe903ab5e143b4020b91c1e1629f5a575ac5855ff0003c731"
  end

  def install
    # LocalVQE goes into libexec/models, where clean.py looks. The Whisper and diarization models
    # (~1 GB) do not: shepit-setup downloads them to ~/Library/Application Support/Shepit/models,
    # outside the versioned keg, so an upgrade downloads nothing again.
    resource("localvqe").stage buildpath/"localvqe"
    resource("ggml").stage buildpath/"localvqe/ggml/vendor/ggml"
    cd "localvqe" do
      system "patch", "-p1", "-i", buildpath/"localvqe.patch"
      system "cmake", "-S", "ggml", "-B", "build", *std_cmake_args,
             "-DLOCALVQE_BUILD_SHARED=ON", "-DGGML_METAL=OFF", "-DGGML_BLAS=OFF"
      system "cmake", "--build", "build", "--target", "localvqe_shared"
      (libexec/"models").install Pathname("build/liblocalvqe.dylib").realpath => "liblocalvqe.dylib"
    end
    resource("localvqe-model").stage { (libexec/"models").install Dir["*.gguf"] }

    # Built here, ad-hoc signed with the same bundle id and designated requirement as a git install,
    # so the macOS permissions carry over. It runs the pipeline from opt_libexec, a stable path.
    ENV["SHEPIT_HOMEBREW"] = opt_prefix
    ENV["SHEPIT_COMMIT"] = "Homebrew"
    system "./build.sh", "--bundle", prefix

    libexec.install %w[process-call.sh install.sh build.sh call merge.py clean.py diarize.py
                       fix-prompt.md summary-prompt.md]

    bin.install_symlink libexec/"call"
    (bin/"shepit-setup").write_env_script opt_libexec/"install.sh", SHEPIT_HOMEBREW: opt_prefix
  end

  def caveats
    <<~EOS
      Finish the setup: it downloads the speech models once (~900 MB) and puts Shepit in ~/Applications:
        shepit-setup
      Then allow the microphone and system audio:
        call --test

      Upgrade with `brew upgrade best-username/tap/shepit`: Shepit switches to the new version
      when it next starts (never during a recording). Uninstalling keeps your calls (~/Calls), the models
      (~/Library/Application Support/Shepit) and the settings; to remove the app as well,
      quit Shepit and move ~/Applications/Shepit.app to the Trash.
    EOS
  end

  # `Shepit --selftest` needs the window server, which the test sandbox denies; tests/test_homebrew.sh
  # runs it on the installed keg.
  test do
    app = prefix/"Shepit.app"
    assert_match 'designated => identifier "local.callrecorder"', shell_output("codesign -d -r- #{app} 2>&1")
    plist = app/"Contents/Info.plist"
    assert_match opt_libexec.to_s, shell_output("/usr/libexec/PlistBuddy -c 'Print :CallRecorderRepo' #{plist}")
    assert_path_exists libexec/"models/liblocalvqe.dylib"
    assert_path_exists libexec/"models/localvqe-v1.4-aec-200K-f32.gguf"
  end
end

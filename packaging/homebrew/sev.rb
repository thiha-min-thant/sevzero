# Rendered by hack/render-homebrew-formula.sh from release checksums.txt.
class Sev < Formula
  desc "Practice Linux and Kubernetes troubleshooting in broken sandboxes"
  homepage "https://github.com/thiha-min-thant/sevzero"
  license "Apache-2.0"

  on_macos do
    on_arm do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v0.3.0/sev_v0.3.0_darwin_arm64.tar.gz"
      sha256 "4f2a23fcb550d85917ba6cc6a75f1144ac200ddabc37aad124885b0a04d5b194"
    end

    on_intel do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v0.3.0/sev_v0.3.0_darwin_amd64.tar.gz"
      sha256 "daac66ac349b31fdd9f8791bb41b43b33f2123324c92f95775fae4c1dcc95d82"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v0.3.0/sev_v0.3.0_linux_arm64.tar.gz"
      sha256 "e9b802af1cc2594dad562e0b2bf00b7844becd46b640fc1a48deac4229435ed2"
    end

    on_intel do
      url "https://github.com/thiha-min-thant/sevzero/releases/download/v0.3.0/sev_v0.3.0_linux_amd64.tar.gz"
      sha256 "c5c1a775399443a1ef78e35b78b1641c7150c2a0acb92afb5ade79d70d8f71f6"
    end
  end

  def install
    bin.install "sev"
  end

  def caveats
    <<~EOS
      Download scenarios and exam question banks into ~/.sevzero/repo:
        sev init

      Verify your local prerequisites (Docker, kind, kubectl):
        sev doctor
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/sev version")
  end
end

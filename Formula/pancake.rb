class Pancake < Formula
  desc "Collection of useful shell scripts"
  homepage "https://github.com/thiagowfx/pancake"
  url "https://github.com/thiagowfx/pancake/archive/refs/tags/2027.01.02.3.tar.gz"
  sha256 "0a471fbd069a8d4911e784962eafe78eee3c7b1afee6b1a84cd57f28b2b18fa5"
  head "https://github.com/thiagowfx/pancake.git", branch: "master"

  # Script definitions: [directory, script_file, command_name]
  SCRIPTS = [
    # keep-sorted start
    ["apknew", "apknew.sh", "apknew"],
    ["aws_china_mfa", "aws_china_mfa.sh", "aws_china_mfa"],
    ["copy", "copy.sh", "copy"],
    ["friendly_ping", "friendly_ping.sh", "friendly_ping"],
    ["git_world", "git_world.sh", "git-world"],
    ["github_ooo", "github_ooo.sh", "github_ooo"],
    ["helm_template_diff", "helm_template_diff.sh", "helm_template_diff"],
    ["hr", "hr.sh", "hr"],
    ["http_server", "http_server.sh", "http_server"],
    ["img_optimize", "img_optimize.sh", "img_optimize"],
    ["is_online", "is_online.sh", "is_online"],
    ["murder", "murder.sh", "murder"],
    ["nato", "nato.sh", "nato"],
    ["notify", "notify.sh", "notify"],
    ["ocr", "ocr.sh", "ocr"],
    ["op_login_all", "op_login_all.sh", "op_login_all"],
    ["pdf_password_remove", "pdf_password_remove.sh", "pdf_password_remove"],
    ["pr_dash", "pr_dash.sh", "pr_dash"],
    ["pr_outbox", "pr_outbox.sh", "pr_outbox"],
    ["radio", "radio.sh", "radio"],
    ["randwords", "randwords.sh", "randwords"],
    ["retry", "retry.sh", "retry"],
    ["review_queue", "review_queue.sh", "review_queue"],
    ["sd_world", "sd_world.sh", "sd_world"],
    ["spawn", "spawn.sh", "spawn"],
    ["ssh_mux_restart", "ssh_mux_restart.sh", "ssh_mux_restart"],
    ["timer", "timer.sh", "timer"],
    ["try", "try.sh", "try"],
    ["uwatch", "uwatch.sh", "uwatch"],
    ["vimtmp", "vimtmp.sh", "vimtmp"],
    ["wt", "wt.sh", "git-wt"],
    # keep-sorted end
  ].freeze

  def install
    SCRIPTS.each do |dir, script, command|
      if command.start_with?("git-")
        FileUtils.cp "#{dir}/#{script}", command
        bin.install command
      else
        bin.install "#{dir}/#{script}" => command
      end
    end

    # Man pages are pre-generated into man/ (see `just man`)
    man1.install Dir["man/*.1"]
  end

  test do
    SCRIPTS.each do |_, _, command|
      assert_path_exists bin/command
      assert_predicate bin/command, :executable?
    end
  end
end

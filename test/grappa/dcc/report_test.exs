defmodule Grappa.Dcc.ReportTest do
  use ExUnit.Case, async: true

  alias Grappa.Dcc.{Policy, Report}
  alias Grappa.IRC.Message

  @peer "Vjt"

  describe "render/2 — a delivered file is the peer speaking" do
    test "is attributed to the peer's nick, RAW-cased" do
      report = Report.render({:delivered, "archive.zip", "https://example.test/dcc/abc"}, @peer)

      assert report.sender == @peer
      assert report.kind == :privmsg
    end

    test "carries the filename and the link" do
      report = Report.render({:delivered, "archive.zip", "https://example.test/dcc/abc"}, @peer)

      assert report.body =~ "archive.zip"
      assert report.body =~ "https://example.test/dcc/abc"
    end

    test "is prefixed with an emoji OUTSIDE cic's inline-media set" do
      # cic's mediaLink.ts keys inline rendering off a CLOSED emoji map
      # (📸 image / 🎬 video / 🎵 audio). A DCC file is arbitrary
      # stranger-pushed bytes served as octet-stream + attachment, and
      # issue 2089 forbids any sniff that PROMOTES a type — so the
      # prefix must not be one cic renders. This asserts the property,
      # not the decoration.
      report = Report.render({:delivered, "a.bin", "https://example.test/dcc/abc"}, @peer)

      assert report.body =~ "📥"
      refute report.body =~ "📸"
      refute report.body =~ "🎬"
      refute report.body =~ "🎵"
    end
  end

  describe "render/2 — a failure is GRAPPA speaking, never the peer" do
    # Attributing "the connection was refused" to the peer's nick would
    # put words in a stranger's mouth in the user's own scrollback. The
    # tree already has the closed-set value for "nobody said this and it
    # did not come off the wire", and the `$server` link-failure row is
    # the precedent this follows.
    for {label, failure} <- [
          {"a refused connection", :connect_refused},
          {"a connect timeout", :connect_timeout},
          {"a stalled sender", :idle_timeout},
          {"a sender too slow for its own declaration", {:too_slow, 12, 100, 600_000}},
          {"a truncated transfer", {:short_transfer, 40, 100}},
          {"a network error", {:tcp, :ehostunreach}},
          {"a storage error", {:fs, :enospc}}
        ] do
      test "#{label} is anonymous and event-tier" do
        report = Report.render({:failed, "a.bin", unquote(Macro.escape(failure))}, @peer)

        assert report.sender == Message.anonymous_sender()
        assert report.kind == :server_event
      end

      test "#{label} still names the peer in the text, so the user knows whose transfer failed" do
        report = Report.render({:failed, "a.bin", unquote(Macro.escape(failure))}, @peer)

        assert report.body =~ @peer
      end

      test "#{label} produces a non-empty body — silence is the one forbidden outcome" do
        report = Report.render({:failed, "a.bin", unquote(Macro.escape(failure))}, @peer)

        assert is_binary(report.body)
        assert String.trim(report.body) != ""
      end
    end

    test "a truncated transfer reports both counts — 'it failed' alone does not tell the user how far it got" do
      report = Report.render({:failed, "a.bin", {:short_transfer, 40, 100}}, @peer)

      assert report.body =~ "40"
      assert report.body =~ "100"
    end

    test "a sender stopped at the deadline reports what arrived and how long it took" do
      # The deadline is derived, not configured, so the sentence carries
      # what was OBSERVED — a user reading "it was too slow" alone could
      # not tell a stalled trickle from a file that was nearly there.
      report = Report.render({:failed, "a.bin", {:too_slow, 12, 100, 600_000}}, @peer)

      assert report.body =~ "12"
      assert report.body =~ "100"
      # In seconds: the milliseconds the term carries are not a unit a
      # reader of the row should have to divide.
      assert report.body =~ "600"
      refute report.body =~ "600000"
    end

    test "distinct failures produce distinct text — a shared message would hide which one happened" do
      failures = [
        :connect_refused,
        :connect_timeout,
        :idle_timeout,
        {:too_slow, 12, 100, 600_000},
        {:short_transfer, 40, 100},
        {:tcp, :ehostunreach},
        {:fs, :enospc}
      ]

      bodies = Enum.map(failures, fn f -> Report.render({:failed, "a.bin", f}, @peer).body end)

      assert length(Enum.uniq(bodies)) == length(bodies)
    end
  end

  describe "render/2 — a refused offer is reported, not dropped" do
    for {label, refusal} <- [
          {"passive DCC", :passive_unsupported},
          {"an unsupported subcommand", {:unsupported_subcommand, "RESUME"}},
          {"a malformed offer", :malformed}
        ] do
      test "#{label} is anonymous, event-tier and non-empty" do
        report = Report.render({:refused, unquote(Macro.escape(refusal))}, @peer)

        assert report.sender == Message.anonymous_sender()
        assert report.kind == :server_event
        assert String.trim(report.body) != ""
        assert report.body =~ @peer
      end
    end

    test "an unsupported subcommand names the verb it declined" do
      report = Report.render({:refused, {:unsupported_subcommand, "RESUME"}}, @peer)

      assert report.body =~ "RESUME"
    end

    test "the three refusals read differently from one another" do
      bodies =
        Enum.map(
          [:passive_unsupported, {:unsupported_subcommand, "RESUME"}, :malformed],
          fn r -> Report.render({:refused, r}, @peer).body end
        )

      assert length(Enum.uniq(bodies)) == 3
    end
  end

  describe "render/2 — the peer-supplied filename is neutralised for DISPLAY" do
    # The parser preserves the filename verbatim on purpose (it is
    # evidence of what the peer sent). THIS is the display boundary, so
    # this is where it gets made safe to render.
    test "control bytes are stripped — a CTCP or mIRC-colour byte must not reach a rendered row" do
      report = Report.render({:delivered, "ev\x03il\x01.zip", "https://example.test/x"}, @peer)

      refute report.body =~ "\x03"
      refute report.body =~ "\x01"
    end

    test "newlines are stripped — a filename must not forge a second line" do
      report = Report.render({:delivered, "a\r\nPRIVMSG #chan :owned", "https://example.test/x"}, @peer)

      refute report.body =~ "\n"
      refute report.body =~ "\r"
    end

    test "an absurdly long filename is capped so one offer cannot flood the row" do
      report = Report.render({:delivered, String.duplicate("a", 4_000), "https://example.test/x"}, @peer)

      assert byte_size(report.body) < 1_000
    end

    test "an all-control filename still yields a usable line rather than an empty name" do
      report = Report.render({:delivered, "\x01\x02\x03", "https://example.test/x"}, @peer)

      assert String.trim(report.body) != ""
      assert report.body =~ "https://example.test/x"
    end

    test "an ordinary unicode filename survives intact — the strip is control bytes, not non-ASCII" do
      report = Report.render({:delivered, "relazione-annuale-è.pdf", "https://example.test/x"}, @peer)

      assert report.body =~ "relazione-annuale-è.pdf"
    end

    test "the same neutralisation applies on the failure path" do
      report = Report.render({:failed, "ev\x03il\r\n.zip", :connect_refused}, @peer)

      refute report.body =~ "\x03"
      refute report.body =~ "\n"
    end
  end

  describe "render/2 — a POLICY refusal names the axis, not just the verdict" do
    # Three independent axes (address class, size, rate) plus the disk
    # budget and the held-set ceiling. They stayed separate atoms so the
    # sentence tells the operator what to DO: ask for a smaller file, stop
    # talking to this peer, or come back tomorrow. A single "refused"
    # would say none of that.
    test "an unroutable address says the bouncer will not dial it" do
      report = Report.render({:refused, :ssrf_blocked}, @peer)

      assert report.kind == :server_event
      assert report.body =~ "not one this bouncer will dial"
    end

    test "an oversized offer quotes the ceiling the REFUSAL carried" do
      # issue 2185 — the ceiling is an operator setting, and the term
      # carries the value that actually refused the offer. This module does
      # not re-read it, which is why this test still needs no Repo.
      report = Report.render({:refused, {:too_large, 100 * 1024 * 1024}}, @peer)

      assert report.body =~ "100 MB"
    end

    test "a ceiling that is not a whole number of MiB is not silently rounded down to a lie" do
      # `div/2` was safe while the cap was a compile-time power-of-two
      # multiple of a MiB. An operator typing the natural 100_000_000 makes
      # a 95.367 MiB ceiling, which `div/2` printed as "95" — understating
      # the limit by a third of a MB.
      report = Report.render({:refused, {:too_large, 100_000_000}}, @peer)

      assert report.body =~ "95.3 MB"
    end

    test "the printed ceiling is never ABOVE the real one — truncated, never rounded up" do
      # A user who resends at exactly the figure they read must not be
      # refused a second time, so the rounding direction is load-bearing.
      report = Report.render({:refused, {:too_large, 99_614_720}}, @peer)

      # 99_614_720 bytes is 95.0 MiB exactly — no decimal to print.
      assert report.body =~ "95 MB"
      refute report.body =~ "95.0"
    end

    test "a sub-MiB ceiling no longer prints as the '0 MB' that div/2 produced" do
      # One byte under a MiB used to render "larger than the 0 MB limit".
      report = Report.render({:refused, {:too_large, 1_048_575}}, @peer)

      assert report.body =~ "0.9 MB"
    end

    test "a spent daily allowance quotes the actual allowance" do
      report = Report.render({:refused, :rate_limited}, @peer)

      assert report.body =~ "#{Policy.daily_accepts()}"
      assert report.body =~ "today"
    end

    test "a full spool blames the spool, not the operator" do
      report = Report.render({:refused, :insufficient_storage}, @peer)

      assert report.body =~ "no room"
    end

    test "a flooded held set is reported too — a silent drop is the one forbidden outcome" do
      report = Report.render({:refused, :too_many_offers}, @peer)

      assert report.body =~ "waiting for an answer"
    end

    test "every policy refusal is GRAPPA speaking, never the peer" do
      # The attribution split holds across the whole vocabulary: none of
      # these sentences was uttered by the sender, so none of them may
      # carry their nick.
      for reason <- [
            :ssrf_blocked,
            {:too_large, 100 * 1024 * 1024},
            :rate_limited,
            :insufficient_storage,
            :too_many_offers
          ] do
        report = Report.render({:refused, reason}, @peer)

        assert report.kind == :server_event, "#{inspect(reason)} was attributed to the peer"
        assert report.sender == Message.anonymous_sender()
      end
    end

    test "every refusal in the closed set renders a distinct, non-empty sentence" do
      # A reason that fell through to a generic string would be a silent
      # loss of exactly the information the axes were split to preserve.
      reasons = [
        :passive_unsupported,
        {:unsupported_subcommand, "CHAT"},
        :malformed,
        :ssrf_blocked,
        {:too_large, 100 * 1024 * 1024},
        :rate_limited,
        :insufficient_storage,
        :too_many_offers
      ]

      bodies = Enum.map(reasons, &Report.render({:refused, &1}, @peer).body)

      assert Enum.uniq(bodies) == bodies
      refute Enum.any?(bodies, &(String.trim(&1) == ""))
    end
  end

  describe "render/2 — an offer that lapsed leaves the only trace there is" do
    # A held offer lives in memory alone. If its expiry wrote nothing, a
    # stranger could offer a file, the banner could come and go while
    # nobody was looking, and the scrollback would carry no evidence any
    # of it happened. Every offer leaves exactly ONE terminal row — this
    # is the arm for the one nobody answered.
    test "is GRAPPA speaking, never the peer" do
      report = Report.render({:expired, "archive.zip"}, @peer)

      assert report.kind == :server_event
      assert report.sender == Message.anonymous_sender()
    end

    test "names the peer, the file, and the fact that nobody answered" do
      report = Report.render({:expired, "archive.zip"}, @peer)

      assert report.body =~ @peer
      assert report.body =~ "archive.zip"
      assert report.body =~ "expired"
    end

    test "does not read as a refusal — nobody declined it" do
      expired = Report.render({:expired, "archive.zip"}, @peer)
      refused = Report.render({:refused, :too_many_offers}, @peer)

      refute expired.body =~ "declined"
      refute expired.body == refused.body
    end

    test "neutralises the peer-supplied filename like every other arm" do
      report = Report.render({:expired, "ev\x03il\r\n.zip"}, @peer)

      assert report.body =~ Report.display_filename("ev\x03il\r\n.zip")
      refute report.body =~ "\x03"
    end
  end

  describe "display_filename/1 — the banner and the row name the file identically" do
    # Public so `Session.Wire.dcc_offer/6` can carry the SAME string the
    # scrollback row will. Two neutralisations would be one drift away from
    # a consent banner and its outcome row disagreeing about what was sent,
    # which is the one place a reader compares them.
    test "it is the row's name without the row's quotes" do
      # Not a restatement of the expected string: the row is asked what it
      # printed, so a change to either side that does not move the other
      # fails here.
      report = Report.render({:delivered, "holiday.tar.gz", "https://example.test/x"}, @peer)

      assert Report.display_filename("holiday.tar.gz") == "holiday.tar.gz"
      assert report.body =~ ~s{"#{Report.display_filename("holiday.tar.gz")}"}
    end

    test "it neutralises exactly what the row neutralises" do
      assert Report.display_filename("ev\x03il\r\n.zip") == "evil.zip"
      assert byte_size(Report.display_filename(String.duplicate("a", 4_000))) < 1_000
    end

    test "a nameless offer collapses to a printable sentinel, not to an empty field" do
      # An empty `filename` on the wire would render as a banner offering
      # nothing, with no way to tell it from a missing key.
      assert Report.display_filename("\x01\x02\x03") == "(unnamed)"
      assert Report.display_filename("   ") == "(unnamed)"
    end

    test "a peer who literally names a file (unnamed) is still quoted in the row" do
      # The sentinel is this module speaking and goes unquoted; a name the
      # peer chose is quoted even when it collides with the sentinel, so the
      # row never silently reports a named file as nameless.
      report = Report.render({:delivered, "(unnamed)", "https://example.test/x"}, @peer)

      assert report.body =~ ~s{"(unnamed)"}
    end
  end

  describe "render/2 — the event a client words in its own language (issue 362)" do
    for {outcome, event} <- [
          {{:expired, "a.zip"}, %{code: :dcc_expired, nick: "Vjt", file: "a.zip"}},
          {{:failed, "a.zip", :connect_refused}, %{code: :dcc_connect_refused, nick: "Vjt", file: "a.zip"}},
          {{:failed, "a.zip", :connect_timeout}, %{code: :dcc_connect_timeout, nick: "Vjt", file: "a.zip"}},
          {{:failed, "a.zip", :idle_timeout}, %{code: :dcc_idle_timeout, nick: "Vjt", file: "a.zip"}},
          {{:failed, "a.zip", {:short_transfer, 40, 100}},
           %{code: :dcc_short_transfer, nick: "Vjt", file: "a.zip", received: 40, declared: 100}},
          {{:failed, "a.zip", {:too_slow, 12, 100, 600_000}},
           %{code: :dcc_too_slow, nick: "Vjt", file: "a.zip", received: 12, declared: 100, seconds: 600}},
          {{:failed, "a.zip", {:tcp, :ehostunreach}},
           %{code: :dcc_tcp, nick: "Vjt", file: "a.zip", reason: ":ehostunreach"}},
          {{:failed, "a.zip", {:fs, :enospc}}, %{code: :dcc_fs, nick: "Vjt", file: "a.zip", reason: ":enospc"}},
          {{:refused, :passive_unsupported}, %{code: :dcc_passive, nick: "Vjt"}},
          {{:refused, {:unsupported_subcommand, "CHAT"}}, %{code: :dcc_subcommand, nick: "Vjt", verb: "CHAT"}},
          {{:refused, :malformed}, %{code: :dcc_malformed, nick: "Vjt"}},
          {{:refused, :ssrf_blocked}, %{code: :dcc_address, nick: "Vjt"}},
          {{:refused, {:too_large, 100_000_000}}, %{code: :dcc_too_large, nick: "Vjt", mb: 95.3}},
          {{:refused, :rate_limited}, %{code: :dcc_daily, nick: "Vjt", n: Policy.daily_accepts()}},
          {{:refused, :insufficient_storage}, %{code: :dcc_spool, nick: "Vjt"}},
          {{:refused, :too_many_offers}, %{code: :dcc_too_many, nick: "Vjt"}}
        ] do
      test "#{event.code} carries what its sentence names" do
        assert Report.render(unquote(Macro.escape(outcome)), @peer).event == unquote(Macro.escape(event))
      end
    end

    test "a delivered file has no words of ours, so no event" do
      assert Report.render({:delivered, "a.zip", "https://example.test/x"}, @peer).event == nil
    end

    test "the file name is neutralised here too, and a nameless one is null" do
      assert Report.render({:expired, "ev\x03il\r\n.zip"}, @peer).event.file == "evil.zip"
      assert Report.render({:expired, "\x01\x02"}, @peer).event.file == nil
    end

    test "cicchetto words exactly the codes of this type" do
      {:ok, types} = Code.Typespec.fetch_types(Report)

      {:type, {:code, {:type, _, :union, atoms}, _}} =
        Enum.find(types, &match?({:type, {:code, _, _}}, &1))

      ours = Enum.sort(for {:atom, _, code} <- atoms, do: Atom.to_string(code))

      source = File.read!("cicchetto/src/lib/serverRows.ts")
      theirs = ~r/^  (dcc_\w+): /m |> Regex.scan(source, capture: :all_but_first) |> List.flatten() |> Enum.sort()

      assert ours == theirs
    end
  end
end

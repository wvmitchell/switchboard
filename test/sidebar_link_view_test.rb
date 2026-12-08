# frozen_string_literal: true

require_relative "support/sidebar_case"

module Switchboard
  # The `p` phone-link overlay: opening it, its keys, re-checking its link on every
  # scan, and the layout (header, session line, QR, URL, hint) with its fallbacks.
  # The QR's own encoding is pinned in qr_test.rb; @links is seeded directly here.
  class SidebarLinkViewTest < SidebarCase
    ID_A = "session_01AbCdEfGhJkMnPqRsTuVwXy" # a production-length id: a 55-byte URL, a v4 code
    ID_B = "session_01ZyXwVuTsRqPnMkJhGfEdCb"

    def link(id = ID_A, started_at: 0, pid: 7)
      RemoteLink::Link.new(pid: pid, bridge_id: id, kind: "interactive", started_at: started_at, stale: false)
    end

    def linked(links = [link], nodes: [ws("alpha", path: "/wt/a"), ws("beta", path: "/wt/b")])
      sb = sidebar(nodes: nodes)
      sb.instance_variable_set(:@links, { "/wt/a" => links })
      sb
    end

    def view(sb) = sb.instance_variable_get(:@link_view)

    def open(sb)
      sb.send(:dispatch, "p")
      sb
    end

    def lines(sb, rows: 40, cols: 40)
      body, hint = sb.send(:link_view_lines, rows, cols)
      [body.map { |l| strip_ansi(l) }, hint, body]
    end

    def qr_lines(raw) = raw.select { |l| l.include?("▀") }

    # The workspace line sits right under the tree's own header.
    def name_line(sb, raw: false, cols: 40)
      body = sb.send(:link_view_lines, 40, cols)[0][sb.send(:header, cols).size]
      raw ? body : strip_ansi(body)
    end

    # --- opening ------------------------------------------------------------

    def test_p_on_a_linked_workspace_opens_the_newest_link
      sb = open(linked([link(ID_A), link(ID_B)]))
      assert_equal({ path: "/wt/a", pid: 7, bridge_id: ID_A, qr: {} }, view(sb).merge(qr: {}))
    end

    def test_p_on_an_unlinked_row_or_a_header_does_nothing
      sb = linked
      stub_method(sb, :flash, ->(*) { flunk "no flash on a row without a link" }) do
        sb.instance_variable_set(:@cursor, 1) # beta, no link
        sb.send(:dispatch, "p")
        assert_nil view(sb)
        tree = sidebar(nodes: [Tree::Node.new(kind: "proj", project: "app")])
        tree.instance_variable_set(:@links, { "/wt/a" => [link] })
        tree.send(:dispatch, "p")
        assert_nil view(tree)
      end
    end

    def test_p_on_a_branch_row_shows_its_workspaces_link
      branch = Tree::Node.new(kind: "br", project: "app", path: "/wt/a", branch: "feat", active: true)
      sb = linked(nodes: [branch])
      open(sb)
      assert_equal "/wt/a", view(sb)[:path]
    end

    # --- keys -----------------------------------------------------------------

    def test_tab_steps_through_several_links_and_the_header_counts
      sb = open(linked([link(ID_A), link(ID_B)]))
      assert_match(%r{alpha\s+1/2\z}, name_line(sb))
      sb.send(:dispatch, "\t")
      assert_equal ID_B, view(sb)[:bridge_id]
      assert_match(%r{alpha\s+2/2\z}, name_line(sb))
      assert_includes lines(sb)[0].join, ID_B[-10..], "the URL under the code is the second link"
      sb.send(:dispatch, "\t")
      assert_equal ID_A, view(sb)[:bridge_id], "wraps around"
    end

    def test_one_link_has_no_count_and_tab_does_nothing
      sb = open(linked)
      assert_equal "app/alpha", name_line(sb).strip
      sb.send(:dispatch, "\t")
      assert_equal ID_A, view(sb)[:bridge_id]
      assert_equal "any key closes", lines(sb)[1]
    end

    def test_arrows_resize_and_keep_the_overlay_open
      sb = open(linked)
      sb.send(:dispatch, "\e[C")
      assert sb.instance_variable_get(:@resized), "→ still widens the pane"
      refute_nil view(sb)
    end

    def test_any_other_key_closes_without_firing_its_action
      sb = open(linked)
      stub_method(sb, :quit, ->(*) { flunk "q only closes the overlay" }) do
        assert sb.send(:dispatch, "q")
      end
      assert_nil view(sb)
    end

    def test_a_digit_closes_the_overlay_without_starting_a_count
      sb = open(linked)
      assert sb.send(:handle, "3")
      assert_nil view(sb)
      assert_nil sb.instance_variable_get(:@count)
    end

    def test_pokes_run_their_handlers_and_leave_the_overlay_open
      sb = open(linked)
      ran = []
      stub_method(sb, :reload_and_refresh, ->(*) { ran << :reload }) do
        stub_method(sb, :warm_poke, ->(*) { ran << :warm }) do
          sb.send(:dispatch, "\f")
          sb.send(:dispatch, Sidebar::WARM_POKE_BYTE)
          sb.send(:dispatch, "\e[O")
        end
      end
      assert_equal %i[reload warm], ran, "a switch-in poke still reloads (and so re-checks the link)"
      refute_nil view(sb)
    end

    # Value: protects=the #64 lone-pane fast reap still exits the loop while the p overlay is
    # open; fails_when=link_view_key calls poke but returns true (focus-in's false is dropped);
    # why_new=only focus-out was dispatched under the overlay; seam=none; no_claim=real pane death
    def test_a_lone_pane_focus_in_still_exits_the_loop_under_the_overlay
      sb = open(linked)
      stub_method(sb, :focus_in, ->(*) { true }) do
        refute sb.send(:dispatch, "\e[I"), "focus-in's exit signal passes through the overlay"
      end
    end

    # --- re-checking the link on every scan --------------------------------------

    def test_a_reordered_scan_keeps_the_same_session
      sb = open(linked([link(ID_A), link(ID_B)]))
      sb.send(:dispatch, "\t") # now on B
      sb.instance_variable_set(:@links, { "/wt/a" => [link(ID_B), link(ID_A)] })
      sb.send(:revalidate_link_view)
      assert_equal ID_B, view(sb)[:bridge_id]
    end

    def test_an_ended_link_falls_back_to_the_newest_remaining_one
      sb = open(linked([link(ID_A), link(ID_B)]))
      sb.instance_variable_set(:@links, { "/wt/a" => [link(ID_B)] })
      sb.send(:revalidate_link_view)
      assert_equal ID_B, view(sb)[:bridge_id]
    end

    def test_the_last_link_ending_closes_back_to_the_tree_without_a_flash
      sb = open(linked)
      sb.instance_variable_set(:@links, {})
      stub_method(sb, :flash, ->(*) { flunk "a scan never blocks on a keypress" }) do
        sb.send(:revalidate_link_view)
      end
      assert_nil view(sb)
    end

    # Value: protects=links refresh even when the agent-dot scan raises (eng D4); fails_when=the
    # @links hydrate moves back into refresh_agents' body (a failed scan keeps an ended link's QR
    # up); why_new=TODOS item (2) had no test; seam=none; no_claim=real session files (stubbed)
    def test_links_refresh_and_the_overlay_closes_even_when_the_dot_scan_raises
      sb = open(linked)
      as = Struct.new(:last_hook_states, :stale_waiting, :last_hook_reports).new({}, {}, {})
      as.define_singleton_method(:scan) { |*, **| raise "hook dir vanished" }
      sb.instance_variable_set(:@agent_state, as)
      stub_method(RemoteLink, :scan, ->(*, **) { {} }) do
        refute sb.send(:refresh_agents, refresh_prs: false), "the dot scan still reports its failure"
      end
      assert_equal({}, sb.instance_variable_get(:@links))
      assert_nil view(sb)
    end

    # --- layout ---------------------------------------------------------------

    def test_layout_reads_header_workspace_code_url_at_the_default_width
      sb = open(linked)
      text, hint, raw = lines(sb)
      assert_equal strip_ansi(sb.send(:header, 40).join("\n")), text[0], "the tree's header (wordmark here)"
      assert_equal "app/alpha", text[1].strip
      assert_equal "", text[2]
      refute_includes text.join, "fix the rename bug", "no session name"
      qr = qr_lines(raw)
      assert_equal 21, qr.size, "33 modules + 4 above and below, two per row"
      assert(qr.all? { |l| strip_ansi(l).length == 39 }, "3-module margin each side at 40 cols")
      assert_equal ["https://claude.ai/code/session_01AbCdEfG", "hJkMnPqRsTuVwXy"], text.last(2)
      assert_equal "any key closes", hint
    end

    def test_the_code_uses_the_themes_black_and_bright_white
      raw = lines(open(linked))[2]
      assert(qr_lines(raw).all? { |l| l.include?("38;5;") && l =~ /38;5;(0|15);48;5;(0|15)m/ })
      refute(qr_lines(raw).any? { |l| l =~ /5;(16|231)m/ }, "not the fixed cube colors")
    end

    def test_a_wider_pane_centers_the_code_at_the_same_size
      raw = lines(open(linked), cols: 60)[2]
      row = strip_ansi(qr_lines(raw).first)
      assert_equal 9, row[/\A */].size, "41 cols wide (4-module margin) centered in 60"
      assert_equal 50, row.length
    end

    def test_the_vertical_margin_shrinks_before_the_code_gives_up
      sb = open(linked)
      assert_equal 21, qr_lines(lines(sb, rows: 28)[2]).size
      assert_equal 19, qr_lines(lines(sb, rows: 26)[2]).size, "2 modules above and below"
      text, hint = lines(sb, rows: 25)
      assert_includes text, "pane too short for the QR"
      assert_equal "pane too short · any key closes", hint
    end

    # Value: protects=a link QR can't encode degrades to the readable URL, never a raise in the
    # render loop; fails_when=the nil-matrix guard goes (nil.size) or BRIDGE_ID's bound widens
    # unguarded; why_new=no test hit the nil branch; seam=none; no_claim=what RemoteLink accepts
    def test_a_link_too_long_to_encode_shows_the_url_instead
      long = link("session_#{'x' * 100}")
      text, hint, raw = lines(open(linked([long])))
      assert_includes text, "no QR for this link"
      assert_empty qr_lines(raw)
      assert_equal long.url, text.last(4).join, "the whole URL, wrapped at the pane width"
      assert_equal "any key closes", hint
    end

    # Value: protects=with several links the 1/2 count stays visible and the header fits the pane;
    # fails_when=a long name pushes the count off or the header overflows cols; why_new=tab test
    # uses a short name only; seam=none; no_claim=wide-char names
    def test_a_long_name_gives_way_so_the_count_stays_in_the_header
      nodes = [ws("a-very-long-workspace-name-that-will-not-fit", path: "/wt/a")]
      sb = open(linked([link(ID_A), link(ID_B)], nodes: nodes))
      header = name_line(sb)
      assert_equal 40, header.length, "fills the pane exactly"
      assert header.start_with?("app/a-very"), header
      assert header.end_with?(" 1/2"), header
    end

    def test_too_narrow_shows_the_url_and_says_widen
      text, hint = lines(open(linked), cols: 30)
      assert_includes text, "too narrow for the QR"
      assert_equal "https://claude.ai/code/session", text[-2]
      assert_equal "→ widen · any key closes", hint
    end

    def test_the_code_is_built_once_while_the_overlay_is_open
      sb = open(linked)
      built = 0
      real = QR.method(:matrix)
      stub_method(QR, :matrix, ->(s, **kw) { built += 1; real.call(s, **kw) }) do
        2.times { sb.send(:link_view_lines, 40, 40) }
      end
      assert_equal 1, built
    end

    def test_the_overlay_does_not_animate
      sb = open(linked)
      sb.instance_variable_set(:@visible, true)
      sb.instance_variable_set(:@agents, { "/wt/a" => :thinking })
      refute sb.send(:pulsing?)
    end

    def test_the_help_legend_names_the_live_qr_key
      assert_includes strip_ansi(sidebar.send(:legend_lines, 80).join(" ")), "phone link on · p shows a QR"
      File.write(Config.path, YAML.dump("sidebar_keys" => { "phone_link" => "x" }))
      assert_includes strip_ansi(sidebar.send(:legend_lines, 80).join(" ")), "phone link on · x shows a QR"
      File.write(Config.path, YAML.dump("sidebar_keys" => { "rename" => "p" }))
      legend = strip_ansi(sidebar.send(:legend_lines, 80).join(" "))
      refute_includes legend, "shows a QR", "an unbound key gets no hint"
    end

    # Value: protects=every poke byte keeps doing its job under the p overlay; fails_when=a byte
    # is added to POKE_BYTES without an arm in poke (it would silently do nothing there);
    # why_new=maintainability review, ship of v0.54.0; seam=none; no_claim=what each handler does
    def test_every_poke_byte_has_a_handler
      handlers = %i[reload_and_refresh warm_poke reload_config_and_rebuild focus_in]
      Sidebar::POKE_BYTES.each do |byte|
        sb = sidebar
        sb.instance_variable_set(:@focused, true) # so focus-out must clear it
        ran = []
        handlers.each { |m| sb.define_singleton_method(m) { ran << m; false } }
        sb.send(:poke, byte)
        assert(ran.any? || byte == "\e[O" && sb.instance_variable_get(:@focused) == false,
               "poke has no arm for #{byte.inspect}")
      end
    end

    # Value: protects=the header still names the workspace when no ws row matches (a branch row
    # whose ws row is filtered away); fails_when=the fallback raises on a nil node or shows a
    # wrong label; why_new=the branch-row test checked only the path; seam=none; no_claim=none
    def test_the_header_falls_back_to_the_folder_name_without_a_ws_row
      branch = Tree::Node.new(kind: "br", project: "app", path: "/wt/a", branch: "feat", active: true)
      sb = open(linked(nodes: [branch]))
      assert_equal "a", name_line(sb).strip
    end

    # Value: protects=at the fit boundary (cols = n+4) the code still draws, with the 2-module
    # floor (eng D5); fails_when=the floor or the fit check moves by one; why_new=only 40 and 60
    # cols were asserted; seam=none; no_claim=how it looks (Will, sandbox)
    def test_the_margin_drops_to_two_at_the_fit_boundary
      raw = lines(open(linked), cols: 37)[2]
      assert(qr_lines(raw).all? { |l| strip_ansi(l).length == 37 }, "33 modules + 2 each side")
      assert_includes lines(open(linked), cols: 36)[0], "too narrow for the QR"
    end

    # Value: protects=switching back to a session re-checks its link at once (eng D9): the C-l poke
    # runs the reload, and a link that ended closes the overlay; fails_when=pokes are swallowed
    # under the overlay again or the reload stops reaching refresh_agents' ensure; why_new=the
    # poke test stubbed the reload; seam=none (stubs reload's heavy rebuild); no_claim=real tmux
    def test_a_switch_back_poke_closes_the_overlay_when_its_link_ended
      sb = open(linked)
      as = Struct.new(:last_hook_states, :stale_waiting, :last_hook_reports).new({}, {}, {})
      as.define_singleton_method(:scan) { |*, **| {} }
      sb.instance_variable_set(:@agent_state, as)
      stub_method(Tmux, :visible?, ->(*) { true }) do
        stub_method(sb, :reload_due?, ->(*) { true }) do
          stub_method(sb, :reload, ->(**) { sb.send(:refresh_agents, refresh_prs: false) }) do
            stub_method(RemoteLink, :scan, ->(*, **) { {} }) { sb.send(:dispatch, "\f") }
          end
        end
      end
      assert_nil view(sb)
    end

    # Value: protects=closing the QR returns you to the row you pressed p on, even if focus moved
    # meanwhile (review D2); fails_when=focus_in jumps the cursor to the current workspace under
    # the overlay; why_new=red team, ship of v0.54.0; seam=none; no_claim=real focus events (smoke)
    def test_focus_in_under_the_overlay_keeps_the_p_row
      sb = linked
      sb.instance_variable_set(:@cursor, 1) # beta
      sb.instance_variable_set(:@links, { "/wt/b" => [link] })
      sb.instance_variable_set(:@current_path, "/wt/a")
      sb.instance_variable_set(:@visible, true)
      open(sb)
      stub_method(sb, :lone_pane_handled, ->(*) { false }) { sb.send(:dispatch, "\e[I") }
      refute_nil view(sb), "the overlay really opened on beta"
      sb.send(:dispatch, "x")
      assert_equal "/wt/b", sb.send(:current)&.path, "still on beta, where p was pressed"
    end

    # Value: protects=Tab that arrives before the next scan re-checks a vanished link still lands
    # on a live one; fails_when=cycle_link's fallback for a missing id goes (Tab then raises in the
    # input loop); why_new=testing review, ship of v0.54.0; seam=none; no_claim=none beyond protects
    def test_tab_after_the_shown_link_vanished_lands_on_the_first_live_one
      sb = open(linked([link(ID_A), link(ID_B)]))
      other = "session_01CcCcCcCcCcCcCcCcCcCcCcCc"
      sb.instance_variable_set(:@links, { "/wt/a" => [link(ID_B), link(other)] })
      sb.send(:dispatch, "\t")
      assert_equal ID_B, view(sb)[:bridge_id]
    end

    # Value: protects=a sidebar being torn down by a signal doesn't fork the link scan on its way
    # out; fails_when=the ensure runs Presence.links while an Interrupt/SignalException propagates;
    # why_new=red team, ship of v0.54.0; seam=none; no_claim=real SIGTERM delivery
    def test_a_propagating_signal_skips_the_link_refresh
      sb = open(linked)
      as = Struct.new(:last_hook_states, :stale_waiting, :last_hook_reports).new({}, {}, {})
      as.define_singleton_method(:scan) { |*, **| raise Interrupt }
      sb.instance_variable_set(:@agent_state, as)
      scans = 0
      stub_method(RemoteLink, :scan, ->(*, **) { scans += 1; {} }) do
        assert_raises(Interrupt) { sb.send(:refresh_agents, refresh_prs: false) }
      end
      assert_equal 0, scans, "no link scan during teardown"
    end

    # Value: protects=nothing the overlay or the ? legend draws runs past a 20-col pane (the
    # Width floor); fails_when=a fallback reason or the legend's QR hint skips trunc; why_new=red
    # team, ship of v0.54.0 (only 36+ cols were tested); seam=none; no_claim=how it reads
    def test_a_twenty_col_pane_never_overflows
      body, _hint = sidebar_with_links.send(:link_view_lines, 40, 20) # the hint row is trunc'd as it's drawn
      body.each { |l| assert_operator strip_ansi(l).length, :<=, 20, l.inspect }
      sidebar.send(:legend_lines, 20).each { |l| assert_operator strip_ansi(l).length, :<=, 20, l.inspect }
    end

    # Value: protects=a worktree name that isn't valid UTF-8 can't crash the overlay header;
    # fails_when=columns/fit_columns stop scrubbing (the width regex raises ArgumentError in the
    # unrescued render); why_new=red team, ship of v0.54.0; seam=none; no_claim=other byte encodings
    def test_a_non_utf8_worktree_name_still_draws_the_header
      bad = "caf\xE9".dup.force_encoding(Encoding::UTF_8)
      sb = open(linked(nodes: [ws(bad, path: "/wt/a")]))
      assert_includes name_line(sb), "app/caf"
    end

    # Value: protects=an input nobody foresaw, raising while the overlay builds its frame, closes
    # the QR and repaints the tree instead of killing the sidebar (the unrescued run loop); fails_when=
    # the backstop rescue goes or stops closing the overlay; why_new=three review passes each found a
    # new crash path here (Will, ship D4); seam=none (stubs one method to raise); no_claim=write errors
    def test_a_raise_while_building_the_overlay_closes_it_and_repaints_the_tree
      sb = open(linked)
      sb.instance_variable_set(:@visible, true)
      repainted = []
      said = []
      stub_method(sb, :winsize, ->(*) { [40, 40] }) do
        stub_method(sb, :link_view_lines, ->(*) { raise ArgumentError, "unforeseen" }) do
          stub_method(Tmux, :notify, ->(msg) { said << msg }) do
            stub_method(sb, :render, ->(*) { repainted << sb.instance_variable_get(:@link_view) }) { sb.send(:render_link_view) }
          end
        end
      end
      assert_nil view(sb), "the overlay closed"
      assert_equal [nil], repainted, "closed before the repaint, or render would loop back in"
      assert_equal ["switchboard: couldn't draw this link's QR (ArgumentError)"], said, "says why (review D2)"
    end

    # Value: protects=p on an empty tree (no row under the cursor) is a no-op, not a crash in the
    # unrescued input loop; fails_when=open_link_view's nil-node guard goes (nil.kind raises);
    # why_new=only unlinked rows and headers were pressed; seam=none; no_claim=none beyond protects
    def test_p_on_an_empty_tree_does_nothing
      sb = sidebar(nodes: [])
      sb.instance_variable_set(:@links, { "/wt/a" => [link] })
      assert sb.send(:dispatch, "p")
      assert_nil view(sb)
    end

    # Value: protects=the drawn frame seats the hint on the pane's bottom row, truncated to the
    # pane width (the "→ widen" hint is 24 cols, wider than the 20-col floor); fails_when=the
    # frame stops trunc'ing the hint or addresses the wrong row; why_new=the 20-col test checked
    # only the body from link_view_lines, not the frame; seam=none (winsize stubbed); no_claim=tmux
    def test_the_frame_seats_a_truncated_hint_on_the_bottom_row
      sb = open(linked)
      frame = stub_method(sb, :winsize, ->(*) { [30, 20] }) { sb.send(:link_view_frame) }
      refute_nil frame, "the frame built without hitting the backstop"
      hint = frame[/\e\[30;1H\e\[K(.*)\z/m, 1]
      refute_nil hint, "the hint is addressed to row 30"
      assert_operator strip_ansi(hint).length, :<=, 20
      assert strip_ansi(hint).start_with?("→ widen"), strip_ansi(hint)
    end

    # Value: protects=the drawn frame never addresses rows below the pane (a fallback's wrapped URL
    # outgrows a short pane); fails_when=link_view_frame stops capping the body to rows - 1; why_new=
    # red team, ship of v0.54.0; seam=none (winsize stubbed); no_claim=which rows a short pane keeps
    def test_a_short_pane_frame_stays_inside_the_pane
      sb = open(linked)
      frame = stub_method(sb, :winsize, ->(*) { [6, 20] }) { sb.send(:link_view_frame) }
      refute_nil frame, "the frame built without hitting the backstop"
      rows = frame.scan(/\e\[(\d+);1H/).flatten.map(&:to_i)
      assert_operator rows.max, :<=, 6
    end

    # Value: protects=the link refresh still runs when refresh_agents is called from inside an
    # enclosing rescue (where $! is set); fails_when=the guard goes back to $!.nil?; why_new=red
    # team, ship of v0.54.0; seam=none; no_claim=real signal delivery (covered by the signal test)
    def test_the_link_refresh_runs_when_called_from_inside_a_rescue
      sb = open(linked)
      as = Struct.new(:last_hook_states, :stale_waiting, :last_hook_reports).new({}, {}, {})
      as.define_singleton_method(:scan) { |*, **| {} }
      sb.instance_variable_set(:@agent_state, as)
      scans = 0
      stub_method(RemoteLink, :scan, ->(*, **) { scans += 1; {} }) do
        begin
          raise "an unrelated error a caller is handling"
        rescue StandardError
          sb.send(:refresh_agents, refresh_prs: false)
        end
      end
      assert_equal 1, scans
    end

    # Value: protects=a hidden pane's warm repaint that trips the backstop closes its QR without
    # flashing a message in whatever session you're in; fails_when=the notify loses its @visible
    # gate; why_new=red team, ship of v0.54.0; seam=none; no_claim=tmux's client choice
    def test_an_off_screen_backstop_closes_quietly
      sb = open(linked)
      sb.instance_variable_set(:@visible, false)
      said = []
      repainted = []
      stub_method(sb, :winsize, ->(*) { [40, 40] }) do
        stub_method(sb, :link_view_lines, ->(*) { raise ArgumentError, "unforeseen" }) do
          stub_method(Tmux, :notify, ->(msg) { said << msg }) do
            stub_method(sb, :render, ->(*) { repainted << sb.instance_variable_get(:@link_view) }) { sb.send(:render_link_view) }
          end
        end
      end
      assert_nil view(sb)
      assert_empty said
      assert_equal [nil], repainted, "the tree still repaints into the hidden pane's buffer"
    end

    # Value: protects=Tab reaches every link when a crash leftover shares its bridge id with the
    # resumed session; fails_when=the overlay holds a link by bridge id alone (Tab bounces between
    # the two twins, the third link is unreachable, the count stays 1/N); why_new=adversarial review
    # of v0.54.0; seam=none; no_claim=how Claude reuses a bridge id
    def test_tab_reaches_a_third_link_past_two_that_share_a_bridge_id
      sb = open(linked([link(ID_A, pid: 7), link(ID_A, pid: 8), link(ID_B, pid: 9)]))
      seen = 3.times.map { sb.send(:dispatch, "\t") && [view(sb)[:pid], view(sb)[:bridge_id]] }
      assert_equal [[8, ID_A], [9, ID_B], [7, ID_A]], seen
      sb.send(:dispatch, "\t")
    assert_equal "2/3", name_line(sb).split.last, "the header counts the twin as its own link"
    end

    # Value: protects=the open QR stays on its own session when its workspace is renamed and
    # another one is renamed onto the old path; fails_when=revalidate only looks at the held path
    # (the QR silently becomes the other workspace's session); why_new=Codex adversarial review of
    # v0.54.0; seam=none; no_claim=Rename's bridge bookkeeping
    def test_a_renamed_workspace_keeps_its_own_qr_when_another_takes_its_old_path
      sb = open(linked([link(ID_A, pid: 7)]))
      sb.instance_variable_set(:@links, { "/wt/b" => [link(ID_A, pid: 7)], "/wt/a" => [link(ID_B, pid: 9)] })
      sb.send(:revalidate_link_view)
      assert_equal ["/wt/b", 7, ID_A], view(sb).values_at(:path, :pid, :bridge_id)
      assert_includes name_line(sb), "app/beta", "the header follows it too"
    end

    # Value: protects=reconnects with the QR open don't pile up a matrix per old URL; fails_when=
    # revalidate stops pruning the memo; why_new=Codex adversarial review of v0.54.0; seam=none;
    # no_claim=memory use
    def test_the_code_memo_keeps_only_current_links
      sb = open(linked)
      lines(sb)
      sb.instance_variable_set(:@links, { "/wt/a" => [link(ID_B)] })
      sb.send(:revalidate_link_view)
      lines(sb)
      assert_equal [link(ID_B).url], view(sb)[:qr].keys
    end

    # Value: protects=control bytes in a project or folder name never reach the terminal from the
    # overlay header; fails_when=link_view_header draws the name unstripped; why_new=adversarial
    # review of v0.54.0; seam=none; no_claim=the tree rows (their own path)
    def test_the_header_drops_control_bytes_from_the_name
      sb = open(linked(nodes: [ws("evil\e[2Jname", path: "/wt/a")]))
      header = name_line(sb, raw: true)
      refute_includes header, "\e[2J"
      assert_includes strip_ansi(header), "evil[2Jname"
    end

    # Value: protects=keys typed in the same instant as the closing key don't fire on the tree
    # (a buffered d or q after the dismissal); fails_when=closing an overlay leaves the rest of the
    # batch in @typeahead; why_new=adversarial review of v0.54.0; seam=none; no_claim=tokenizing
    def test_keys_after_the_closing_key_in_one_read_do_not_reach_the_tree
      [[->(sb) { open(sb) }, ->(sb) { view(sb) }], [->(sb) { sb.send(:dispatch, "?") }, ->(sb) { sb.instance_variable_get(:@help) }]].each do |opener, still_open|
        sb = linked
        opener.call(sb)
        fired = []
        stub_method(sb, :start_search, ->(*) { fired << :filter }) do
          assert sb.send(:handle, "x/")
        end
        refute still_open.call(sb), "the overlay closed"
        assert_empty fired, "the / typed after the closing x never ran"
      end
    end

    # Value: protects=the QR overlay leads with the same header as the tree (the full one at home or
    # with H), so the pane keeps its identity while the code is up; fails_when=link_view_lines builds
    # its own head again; why_new=Will asked for the full header on the overlay; seam=none;
    # no_claim=the header's contents (sidebar_header tests)
    def test_the_overlay_leads_with_the_trees_full_header_at_home
      sb = open(linked)
      sb.instance_variable_set(:@home, true)
      text, = lines(sb)
      head = sb.send(:header, 40).map { |l| strip_ansi(l) }
      assert_operator head.size, :>, 1, "home draws the full header"
      assert_equal head, text.first(head.size)
      assert_equal "app/alpha", name_line(sb).strip
      refute_empty qr_lines(lines(sb)[2]), "the code still fits under it at 40x40"
    end

    # Value: protects=a tmux poke that lands in the same read as the key closing an overlay still
    # runs (a C-l reload, a C-r config reload, focus); fails_when=the close fence drops the whole
    # batch; why_new=review of v0.54.1 (core + state machines + Codex); seam=reload_and_refresh
    # stubbed; no_claim=tmux's read sizes
    def test_a_poke_after_the_closing_key_still_runs
      [->(sb) { open(sb) }, ->(sb) { sb.send(:dispatch, "?") }].each do |opener|
        sb = linked
        opener.call(sb)
        ran = []
        stub_method(sb, :reload_and_refresh, ->(*) { ran << :reload }) do
          stub_method(sb, :start_search, ->(*) { ran << :filter }) { assert sb.send(:handle, "x\f/") }
        end
        assert_equal [:reload], ran, "the poke ran, the / aimed at the overlay didn't"
      end
    end

    # Value: protects=keys typed at the QR don't run on the tree when a scan (not a key) closes it
    # because the link ended; fails_when=only a dismissing key fences the batch; why_new=Codex
    # review of v0.54.1 (handle("\f/") started a search); seam=reload_and_refresh stubbed to end the
    # link; no_claim=the real scan
    def test_keys_after_a_scan_closes_the_qr_do_not_reach_the_tree
      sb = open(linked)
      fired = []
      ended = lambda do |*|
        sb.instance_variable_set(:@links, {})
        sb.send(:revalidate_link_view)
      end
      stub_method(sb, :reload_and_refresh, ended) do
        stub_method(sb, :start_search, ->(*) { fired << :filter }) { assert sb.send(:handle, "\f/") }
      end
      assert_nil view(sb)
      assert_empty fired
    end

    # Value: protects=a /rc reconnect (same session, new bridge id) keeps the QR on that session,
    # even after a rename, instead of jumping to another link; fails_when=the follow matches the
    # bridge id only; why_new=Codex review of v0.54.1; seam=none; no_claim=Claude's reconnect timing
    def test_a_reconnect_keeps_the_same_session_through_a_rename
      sb = open(linked([link(ID_A, pid: 7)]))
      sb.instance_variable_set(:@links, { "/wt/b" => [link(ID_B, pid: 7)], "/wt/a" => [link("session_01CcCcCcCcCcCcCcCcCcCcCcCc", pid: 9)] })
      sb.send(:revalidate_link_view)
      assert_equal ["/wt/b", 7, ID_B], view(sb).values_at(:path, :pid, :bridge_id)
    end

    # Value: protects=a scan that keeps the link keeps its code, so it isn't rebuilt every few
    # seconds; fails_when=the memo prune drops too much; why_new=testing specialist, review of
    # v0.54.1; seam=QR.matrix counted; no_claim=timing
    def test_a_scan_that_keeps_the_link_keeps_its_code
      sb = open(linked)
      built = 0
      real = QR.method(:matrix)
      stub_method(QR, :matrix, ->(*a, **k) { built += 1; real.call(*a, **k) }) do
        lines(sb)
        sb.send(:revalidate_link_view)
        lines(sb)
      end
      assert_equal 1, built
    end

    # Value: protects=a broken overlay state found during the scan closes the QR instead of killing
    # the pane (revalidate runs in refresh_agents' ensure, outside its rescue); fails_when=the rescue
    # goes; why_new=adversarial review of v0.54.1; seam=a nil memo; no_claim=which bug would cause it
    def test_a_broken_overlay_state_closes_on_the_next_scan
      sb = open(linked)
      view(sb)[:qr] = nil
      sb.send(:revalidate_link_view)
      assert_nil view(sb)
    end

    # Value: protects=the full home header never costs the QR or the URL: it drops to the wordmark
    # when it would, and stays when it fits; fails_when=the overlay always seats the full header (a
    # 28-row home pane loses its code, a tiny one cuts the URL); why_new=review of v0.54.2 (QA probe,
    # red team, Codex); seam=none; no_claim=other header contents
    def test_the_full_header_gives_way_before_the_code_or_the_url
      sb = open(linked)
      sb.instance_variable_set(:@home, true)
      full = sb.send(:header, 40).size
      assert_operator full, :>, 1
      assert_equal full, lines(sb, rows: 40)[0].index("app/alpha".ljust(40)), "room: the full header"
      text, _, raw = lines(sb, rows: 28)
      refute_empty qr_lines(raw), "28 rows: the code stays"
      assert_equal 1, text.index("app/alpha".ljust(40)), "and the header shrinks to the wordmark"
      tiny, = lines(sb, rows: 9)
      assert_includes tiny.join, "hJkMnPqRsTuVwXy", "a tiny pane keeps the whole URL"
    end

    # Value: protects=a name keeps its accents in the QR header (a decomposed é stays é) while
    # losing terminal controls; fails_when=names lose combining marks again; why_new=review of
    # v0.54.1 (Codex, red team, adversarial); seam=none; no_claim=NFC normalization
    def test_the_header_keeps_a_decomposed_accent
      sb = open(linked(nodes: [ws("café", path: "/wt/a")]))
      assert_includes name_line(sb), "café"
    end

    # Value: protects=a combining accent takes no column, so the header's count stays flush right
    # and the name isn't cut early; fails_when=columns counts a combining mark as one; why_new=
    # pass-2 review of v0.54.2; seam=none; no_claim=terminals that draw marks oddly
    def test_a_decomposed_name_keeps_the_count_flush_right
      sb = open(linked([link(ID_A), link(ID_B)], nodes: [ws("café", path: "/wt/a")]))
      line = name_line(sb)
      assert line.end_with?("1/2"), line
      assert_equal 40, line.each_char.count { |c| !c.match?(/\p{Mn}/) }, "40 visible columns"
    end

    # Value: protects=the header choice reads whether the code was drawn, not whether a ▀ appears
    # somewhere in the text; fails_when=the score sniffs the body for ▀ (a name holding one keeps
    # the full header and loses the code); why_new=pass-2 review of v0.54.2; seam=none; no_claim=none
    def test_a_name_with_a_half_block_does_not_fool_the_header_choice
      sb = open(linked(nodes: [ws("a▀b", path: "/wt/a")]))
      sb.instance_variable_set(:@home, true)
      _, hint, raw = lines(sb, rows: 28)
      assert_equal "any key closes", hint, "the code drew, under the wordmark only"
      assert_operator qr_lines(raw).size, :>, 1
    end

    def sidebar_with_links = open(linked)
  end
end

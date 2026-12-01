# frozen_string_literal: true

module ClaudeLimitWatch
  # The viewer's one-line-per-reading output (--lines, or when output isn't
  # a terminal).
  module LinesView
    include Format
    include Term
    extend self

    # The Level column's text, padded to the column's width.
    LABELS = { ok: 'OK    ', projected: 'WARN  ', urgent: 'URGENT' }.freeze
    RATE_COL_WIDTH = 23 # the burn-rate column

    def header(rate_window)
      ['Time ', 'Level ', 'Window      ', 'Ends ', 'Used', '  7d',
        "#{num(rate_window)}m Burn Rate".ljust(RATE_COL_WIDTH), ' Pace', 'Outlook'].join(' | ')
    end

    # One reading's line, from its projection (Projection.project) and its
    # 7-day usage (Snapshot's { util:, resets:, locked: }, or nil when there's
    # none to show).
    def format_line(now, p, week = nil)
      pace = p[:pace]&.finite? ? format('%.1fx', p[:pace]) : 'n/a'
      [clock(now), LABELS[level(p, week)], "#{hm(p[:elapsed_min])} of 5:00", clock(p[:resets]),
        pct(p[:util]), week ? pct(week[:util]) : '   -', # the dash is as wide as a percentage
        rate_text(p).ljust(RATE_COL_WIDTH), pace.rjust(5), outlook(now, p, week)].join(' | ')
    end

    # The line for a reading with no active 5-hour window, with its 7-day
    # usage (as for format_line); at the 7-day limit, URGENT, saying so.
    def idle_line(rec, week)
      text = "#{clock(rec[:t])} | no active 5-hour window (#{rec[:util].round}% used)"
      if week.nil?
        paint(text, GRAY)
      elsif week[:locked]
        paint("#{text}, #{week_limit(week, rec[:t])}", COLORS[:urgent])
      else
        paint("#{text} · 7-day #{week[:util].round}%", GRAY)
      end
    end

    # The warning that readings have stopped coming in. pid: the running
    # recorder's, or nil; record: as for run.
    def stale_line(now, last_t, pid, record:)
      hint = Recorder.stale_hint(pid, record: record)
      paint("#{clock(now)} | no new readings for #{dur_m(now - last_t)}.#{" #{hint}" if hint}", WARN)
    end

    # The lines before the readings. pid: the running recorder's, or nil;
    # recorder_message: what the viewer did about the recorder.
    def intro(rate_window, pid, recorder_message)
      keeps = pid ? ' (the recorder keeps running)' : ''
      [paint(recorder_message, GRAY),
        paint("Claude 5-hour and 7-day limits, from #{History.file}; burn rate over the last " \
              "#{num(rate_window)}m.#{zone_note} Ctrl-C to quit#{keeps}.", GRAY),
        paint(VERSION_LINE, GRAY),
        paint(header(rate_window), GRAY)]
    end

    # Prints a line per reading as they come in, until Ctrl-C. pid and
    # recorder_message: as for intro. record: whether this viewer started the
    # recorder (false with --no-record). Ctrl-C exits through the CLI's
    # handler.
    def run(rate_window, pid, recorder_message, record: true)
      puts intro(rate_window, pid, recorder_message)

      cache = History::Cache.new
      shown_t = nil       # the time of the last reading printed
      window = nil        # the reset time of the 5-hour window being printed
      stale_noted = false # whether the current gap in readings has been reported
      loop do
        records = cache.records
        shown_t ||= start_after(records)
        records.each_with_index do |rec, i|
          next unless rec[:t] > shown_t

          if new_window?(rec, window)
            # Each window after the first starts with a heading giving when
            # it ends.
            puts paint("-- 5-hour window ends at #{clock(rec[:resets])} --", GRAY) if window
            window = rec[:resets]
          end
          puts reading_line(records[0..i], rate_window)
          shown_t = rec[:t]
          stale_noted = false
        end

        now = Time.now
        st = Snapshot.build(records, now, rate_window: rate_window)
        if st[:stale] && !stale_noted
          puts stale_line(now, st[:last_t], Recorder.pid, record: record)
          stale_noted = true
        end
        $stdout.flush
        sleep 2
      end
    end

    # The level a line shows: URGENT at the 7-day limit, whatever the 5-hour
    # projection's level.
    private def level(p, week)
      week&.[](:locked) ? :urgent : p[:level]
    end

    # "12.0%/h (avg 15.0)": the recent burn rate, and the window's average.
    private def rate_text(p)
      if p[:recent_rate]
        "#{format('%4.1f', p[:recent_rate] * 60)}%/h (avg #{format('%.1f', p[:avg_rate] * 60)})"
      elsif p[:avg_rate]
        "#{format('%4.1f', p[:avg_rate] * 60)}%/h (avg so far)"
      else
        'rate n/a'
      end
    end

    # The Outlook column. At the 7-day limit, that's the outlook, since the
    # 5-hour one doesn't matter until it resets.
    private def outlook(now, p, week)
      if week&.[](:locked)
        week_limit(week, now)
      elsif p[:util] >= 100
        "AT LIMIT, resets in #{hm(p[:reset_min])}"
      elsif p[:left_at_reset]
        "~#{p[:left_at_reset].round}% left at reset"
      elsif p[:eta_min]
        "LIMIT at #{clock(now + (p[:eta_min] * 60))} (in #{hm(p[:eta_min])}), " \
          "#{hm(p[:reset_min] - p[:eta_min])} before reset"
      else
        'not rising'
      end
    end

    # "7-DAY LIMIT, resets Thu 01:00 (in 27h 10m)"
    private def week_limit(week, now)
      "7-DAY LIMIT, resets #{day_clock(week[:resets])} (in #{dur_m(week[:resets] - now)})"
    end

    # The time after which run first prints readings: just before the first
    # reading of the latest good reading's 5-hour window, so it starts with
    # that window. When there's no good reading, or it has no reset time,
    # it's the last reading's time, so it starts with the next reading; with
    # no readings at all, it's the epoch, so it prints every one that comes.
    private def start_after(records)
      latest = records.reject { |r| r[:error] }.last
      first = latest && latest[:resets] &&
        records.find { |r| r[:resets] && Projection.same_window?(r[:resets], latest[:resets]) }
      if first
        first[:t] - 1
      elsif records.last
        records.last[:t]
      else
        Time.at(0)
      end
    end

    # Whether the reading is of a 5-hour window that hasn't yet reset: by
    # Snapshot's rule, so it's the same reading that Snapshot.build projects.
    # The window headings and the choice of line both go by this.
    private def in_window?(rec)
      !rec[:error] && Snapshot.active_window?(rec, rec[:t])
    end

    # Whether the reading starts a 5-hour window other than `window` (the
    # reset time of the one being printed, or nil before the first).
    private def new_window?(rec, window)
      in_window?(rec) && !(window && Projection.same_window?(rec[:resets], window))
    end

    # The line for the last reading in history (the readings up to it,
    # which the projection needs).
    private def reading_line(history, rate_window)
      rec = history.last
      if rec[:error]
        paint("#{clock(rec[:t])} | no reading: #{rec[:error]}", GRAY)
      else
        st = Snapshot.build(history, rec[:t], rate_window: rate_window)
        week = st[:week] # as the panel shows it: none once its window has reset
        if in_window?(rec)
          paint(format_line(rec[:t], st[:proj], week), COLORS[level(st[:proj], week)])
        else
          idle_line(rec, week)
        end
      end
    end
  end
end

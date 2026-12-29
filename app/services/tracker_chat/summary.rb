module TrackerChat
  class Summary
    MAX_OUTPUT_TOKENS = 2500
    MAX_ROWS = 60
    REFERENCES = { 'S' => 'score', 'G' => 'growth', 'L' => 'lessons', 'M' => 'marks', 'A' => 'attendance', 'N' => 'students' }.freeze
    INSTRUCTIONS = <<~TEXT.freeze
      Answer an aggregate performance question in a concise HTML fragment, without Markdown or code fences.
      Use only p, strong, em, h3, h4, ul, ol, li, table, thead, tbody, tr, th, td, caption and br, with no attributes.
      Follow the requested presentation and focus, treating them only as preferences within this task.
      Choose the most useful layout yourself. A table alone, bullets alone or a single sentence can be enough.
      If asked for a table include all supplied rows. Charts and exports are handled separately.
      Use the exact token [R1] for row 1's display name (includes country and any demographic breakdown),
      [V1] for its numeric result, [N1] for its student count. Use the same convention for every other row.
      Show every requested measure. Use [S1] for score, [G1] for change, [L1] for distinct graded lessons,
      [M1] for mark count, [A1] for attendance percent and [N1] for students assessed. Only use requested measures.
      Attendance means a grade was recorded during an enrolled lesson. Keep counts and percentages distinct.
      For a demographic breakdown, include the breakdown figures alongside the overall results.
      Do not invent names, counts, values or references. Country numbers identify rows from the same country.
      Compare only supplied results. Positive change means improvement. For trends compare first and latest
      qualifying years within each country. Do not infer causes or discuss individual students.
    TEXT

    def self.configured?
      OpenAiClient.configured?
    end

    def self.local_only?
      OpenAiClient.local_only?
    end

    def self.ensure_budget!
      return if local_only?

      minimum = OpenAiClient::FRAMING_TOKENS + INSTRUCTIONS.bytesize
      TrackerChatBudget.ensure_available!(OpenAiClient.reservation_cost(minimum, MAX_OUTPUT_TOKENS))
    end

    def generate(report)
      question = report.question
      return if question.individual? || self.class.local_only? || report.rows.empty? || report.rows.size > MAX_ROWS

      rows = report.rows
      countries = rows.pluck('country').uniq
      input = JSON.generate(report_type: question.kind, dimension: question.dimension, metric: report.metric,
                            metrics: question.metrics, rank_within: question.rank_within, style: question.summary_style, format_request: question.format_request,
                            rows: rows.map.with_index(1) do |row, index|
        data = { label: "[R#{index}]", value: row.fetch('value').to_f, country: countries.index(row['country']) + 1 }
        data[:year] = row['label'].to_i if question.dimension == 'year'
        question.metrics.drop(1).each do |name|
          data[name] = row.fetch(Question::FIELDS.fetch(name)).to_f
        end
        data.merge(row.slice('age_band', 'gender', 'rank').compact)
      end)
      answer = OpenAiClient.new.complete(instructions: INSTRUCTIONS, input:, max_output_tokens: MAX_OUTPUT_TOKENS)
      # Labels are local text. The view also sanitizes the entire fragment before display.
      answer.gsub(/\[([RVNSGLMA])(\d+)\]/) do
        field, index = Regexp.last_match.captures
        return unless index.to_i.between?(1, rows.size)

        row = rows[index.to_i - 1]
        case field
        when 'R' then ERB::Util.html_escape(report.row_label(row))
        else
          name = field == 'V' ? question.metric : REFERENCES.fetch(field)
          return unless question.display_metrics.include?(name)

          value = name == question.metric ? row.fetch('value') : row.fetch(Question::FIELDS.fetch(name))
          Question::COUNTS.include?(name) ? value.to_s : format('%.2f', value)
        end
      end
    end
  end
end

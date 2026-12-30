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
      return if report.question.individual? || self.class.local_only? || !report.rows.size.between?(1, MAX_ROWS)

      answer = OpenAiClient.new.complete(instructions: INSTRUCTIONS, input: summary_input(report), max_output_tokens: MAX_OUTPUT_TOKENS)
      resolve_references(answer, report)
    end

    private

    def summary_input(report)
      question = report.question
      countries = report.rows.pluck('country').uniq
      rows = report.rows.map.with_index(1) do |row, index|
        anonymous_row(question, row, index, countries.index(row['country']) + 1)
      end
      JSON.generate(report_type: question.kind, dimension: question.dimension, metric: report.metric, metrics: question.metrics,
                    rank_within: question.rank_within, style: question.summary_style, format_request: question.format_request, rows:)
    end

    def anonymous_row(question, row, index, country)
      data = { label: "[R#{index}]", value: row.fetch('value').to_f, country: }
      data[:year] = row['label'].to_i if question.dimension == 'year'
      question.metrics.drop(1).each { |name| data[name] = row.fetch(Question::FIELDS.fetch(name)).to_f }
      data.merge(row.slice('age_band', 'gender', 'rank').compact)
    end

    def resolve_references(answer, report)
      answer.gsub(/\[([RVNSGLMA])(\d+)\]/) do
        field, index = Regexp.last_match.captures
        return unless index.to_i.between?(1, report.rows.size)

        row = report.rows[index.to_i - 1]
        next ERB::Util.html_escape(report.row_label(row)) if field == 'R'

        name = field == 'V' ? report.question.metric : REFERENCES.fetch(field)
        return unless report.question.display_metrics.include?(name)

        metric_value(report.question, row, name)
      end
    end

    def metric_value(question, row, name)
      value = name == question.metric ? row.fetch('value') : row.fetch(Question::FIELDS.fetch(name))
      Question::COUNTS.include?(name) ? value.to_s : format('%.2f', value)
    end
  end
end

require 'csv'

module TrackerChat
  class Report
    MAX_ROWS = 500
    attr_reader :question, :rows

    def initialize(question:, organizations:, student_scope: nil)
      @question = question
      @scope = ReportScope.new(question, organizations, student_scope)
      @rows = run_query
    end

    def title
      within = question.rank_within == 'overall' ? '' : " by #{question.rank_within}"
      return "Student rankings#{within}" if question.individual?

      "#{metric} by #{question.dimension}"
    end

    def metric
      Question::METRIC_LABELS.fetch(question.metric)
    end

    def row_label(row)
      label = question.dimension == 'country' ? row['label'].titleize : row['label']
      [label, row['partition_label'], row['country']&.titleize.presence, row['age_band'], row['gender']&.humanize].compact.uniq.join(' · ')
    end

    def csv
      raise Question::Unsupported, 'Student rankings are displayed within Tracker.' if question.individual?

      fields = csv_fields
      CSV.generate do |output|
        output << csv_headings
        rows.each { |row| output << row.values_at(*fields).map { |value| csv_cell(value) } }
      end
    end

    private

    def csv_fields
      %w[country partition_label label rank age_band gender] + Question::FIELDS.values_at(*question.display_metrics)
    end

    def csv_headings
      ['Country', 'Ranking within', question.dimension.capitalize, 'Rank', 'Age band', 'Gender'] +
        Question::METRIC_LABELS.values_at(*question.display_metrics)
    end

    def csv_cell(value)
      return value.to_s('F') if value.is_a?(BigDecimal)
      return value unless value.is_a?(String) && value.match?(/\A[\t\r\n]|\A[[:space:]]*[=+\-@＝＋－＠]/)

      "'#{value}"
    end

    def run_query
      Grade.connection_pool.with_connection do |connection|
        connection.transaction(requires_new: true) do
          connection.execute("SET LOCAL statement_timeout = '40s'")
          connection.execute("SET LOCAL work_mem = '32MB'")
          connection.execute('SET LOCAL enable_nestloop = off') if @scope.broad?
          result = connection.select_all(ReportQuery.new(@scope, connection).to_sql, 'Tracker chat report').to_a
          raise Question::Unsupported, 'Too many results. Narrow the dates or organizations.' if result.size > MAX_ROWS

          result
        end
      end
    rescue ActiveRecord::QueryCanceled
      raise Question::Unsupported, 'The report took too long. Try a shorter date range.'
    end
  end
end

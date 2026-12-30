module TrackerChat
  # Labels, grouping and metric names are fixed SQL expressions, never model-supplied SQL.
  class ReportRanking
    KEYS = ReportQuery::KEYS
    LABELS = {
      'student' => ["s.last_name || ', ' || s.first_name", 'JOIN students s ON s.id = entity JOIN organizations org ON org.id = s.organization_id'],
      'country' => ["COALESCE(NULLIF(ranked.country, ''), 'Country not recorded')", nil],
      'year' => ['entity::text', nil],
      'group' => ["g.group_name || ' (' || c.chapter_name || ')'", 'JOIN groups g ON g.id = entity JOIN chapters c ON c.id = g.chapter_id'],
      'chapter' => ['c.chapter_name', 'JOIN chapters c ON c.id = entity'],
      'organization' => ['org.organization_name', 'JOIN organizations org ON org.id = entity'],
      'skill' => ['sk.skill_name', 'JOIN skills sk ON sk.id = entity']
    }.freeze
    PARENTS = {
      'organization' => ['parent.organization_name', 'JOIN organizations parent ON parent.id = bucket'],
      'chapter' => ['parent.chapter_name', 'JOIN chapters parent ON parent.id = bucket'],
      'group' => ['parent.group_name', 'JOIN groups parent ON parent.id = bucket']
    }.freeze
    METRICS = Question::METRICS.index_by(&:itself).freeze

    attr_reader :question, :connection

    def initialize(question, connection)
      @question = question
      @connection = connection
    end

    def ranking_sql
      filter = demographics.presence || 'age_band IS NULL AND gender IS NULL'
      <<~SQL
        results AS (#{results_sql}), ranked AS (
          SELECT #{KEYS}, ROW_NUMBER() OVER (#{partition} ORDER BY #{ordering}, country, entity) AS rank
          FROM results WHERE #{filter}
        )
      SQL
    end

    def result_sql
      label, join = LABELS.fetch(question.dimension)
      parent, parent_join = PARENTS[question.rank_within]
      columns = ["NULLIF(ranked.country, '') AS country", 'rank', 'age_band', 'results.gender', "#{label} AS label"]
      columns.push('s.id AS student_id', 'org.organization_name AS organization') if question.individual?
      columns << "#{parent} AS partition_label" if parent
      <<~SQL
        SELECT #{(columns + metric_columns).join(', ')} FROM ranked JOIN results USING (#{KEYS})
        #{join} #{parent_join}
        WHERE rank <= #{question.limit} #{"AND #{demographics}" if demographics.present?}
        ORDER BY #{result_order}, age_band NULLS FIRST, results.gender NULLS FIRST LIMIT #{Report::MAX_ROWS + 1}
      SQL
    end

    private

    def results_sql
      fields = ['published.*']
      joins = []
      if question.metrics.include?('attendance')
        joins << "JOIN opportunities USING (#{KEYS})"
        fields << '100.0 * graded / possible AS attendance'
      end
      add_lessons(fields, joins) if question.metrics.include?('lessons')
      filter = 'WHERE growth IS NOT NULL' if question.individual? && question.metrics.include?('growth')
      "SELECT #{fields.join(', ')} FROM published #{joins.join(' ')} #{filter}"
    end

    def add_lessons(fields, joins)
      if question.individual?
        fields << 'graded AS lessons'
      else
        joins << "JOIN lesson_counts USING (#{KEYS})"
        fields << 'lesson_counts.lessons'
      end
    end

    def demographics
      filters = []
      filters << "age_band = #{connection.quote(question.age_band)}" if question.age_band
      filters << "gender = #{connection.quote(question.gender)}" if question.gender
      filters.join(' AND ')
    end

    def partition
      case question.rank_within
      when 'country' then 'PARTITION BY country'
      when 'overall' then ''
      else 'PARTITION BY bucket'
      end
    end

    def ordering
      return 'entity ASC' if question.sort == 'chronological'

      direction = question.sort == 'ascending' ? 'ASC' : 'DESC'
      tiebreak = ', marks DESC' if question.individual? && question.metrics != ['growth']
      "#{METRICS.fetch(question.metric)} #{direction}#{tiebreak}"
    end

    def metric_columns
      columns = []
      question.display_metrics.each do |name|
        expression = METRICS.fetch(name)
        expression = "ROUND(#{expression}, 2)" unless Question::COUNTS.include?(name)
        columns << "#{expression} AS #{Question::FIELDS.fetch(name)}"
        columns << "#{expression} AS value" if name == question.metric
      end
      columns
    end

    def result_order
      return 'rank' if question.rank_within == 'overall'
      return 'ranked.country, rank' if question.rank_within == 'country'

      'partition_label, bucket, rank'
    end
  end
end

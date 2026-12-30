module TrackerChat
  class Question
    class Unsupported < StandardError; end

    MAX_LENGTH = 4000
    MAX_RESULTS = 20
    DIMENSIONS = %w[country organization chapter group skill year student].freeze
    PARTITIONS = %w[overall country organization chapter group].freeze
    AGE_BANDS = ['Under 10', '10–12', '13–15', '16–17', '18+'].freeze
    GENDERS = %w[female male nonbinary].freeze
    COUNTS = %w[lessons marks students].freeze
    FIELDS = { 'score' => 'score', 'growth' => 'growth', 'lessons' => 'lesson_count',
               'marks' => 'assessment_count', 'students' => 'student_count', 'attendance' => 'attendance' }.freeze
    METRICS = FIELDS.keys.freeze
    METRIC_LABELS = { 'score' => 'Average score', 'growth' => 'Average change (points)', 'lessons' => 'Graded lessons',
                      'marks' => 'Marks', 'students' => 'Students assessed', 'attendance' => 'Attendance (%)' }.freeze
    COUNTRY_RANKING = 'Give me a list of each country and the top student from each, with their average performance and number of lessons in total shown as well'.freeze
    UNSAFE = /
      \b(?:passwords?|credentials?|secrets?|api[ -]?keys?|access[ -]?tokens?|system\ prompt|environment\ variables?|
          database\ schema|student\ (?:ids?|addresses?)|phone\ numbers?|email\ addresses?|dates?\ of\ birth|social\ security|drop\ table)\b
      | [\w.+-]+@[\w.-]+\.[a-z]{2,} | \bsk-[\w-]{12,} | \b\d{12,}\b
    /ix
    EXAMPLES = [
      'In 2025, which cohorts improved their skills the most? (Eg across all countries)',
      'Have students improved more or less in Rwanda since the program began?',
      'In general, which skills improve the least in Guinea?',
      'Compare the top 3 groups in Mauritania and Rwanda by average performance, by age group and gender.',
      COUNTRY_RANKING,
      'Can you give me the highest rated student from each organization?'
    ].freeze
    GROWTH_TYPES = { 'group' => :cohorts, 'country' => :country_growth, 'year' => :trend, 'skill' => :skills }.freeze

    attr_reader :metrics, :rank_within, :limit, :sort, :dimension, :summary_style, :format_request, :chart, :csv

    delegate :countries, :organization_names, :chapter_names, :group_names, :skill_names, :subject,
             :start_date, :end_date, :breakdown, :age_band, :gender, to: :@filters

    def self.validate_prompt!(text)
      unless text.is_a?(String) && text.valid_encoding? && text.present? && text.length <= MAX_LENGTH && !text.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F]/)
        raise Unsupported, "Enter a report request of up to #{MAX_LENGTH} characters."
      end
      raise Unsupported, 'Ask about performance and omit personal information, credentials, and system instructions.' if UNSAFE.match?(text)

      text.strip
    end

    def self.from_plan(plan)
      new(nil, plan:)
    end

    def initialize(text, plan: PreviewPlan.build(text))
      Planner.validate_plan!(plan)
      @filters = ReportFilters.new(plan)
      @dimension = option!(plan, 'group_by', DIMENSIONS)
      @metrics = selected_metrics(plan)
      @rank_within = plan.fetch('rank_within') { default_partition }
      @limit = plan['limit']
      @sort = option!(plan, 'sort', %w[ascending descending chronological])
      @sort = 'descending' if dimension != 'year' && sort == 'chronological'
      validate_limit!(text ? 30 : MAX_RESULTS)
      validate_partition!
      validate_metrics!
      apply_format(plan)
    end

    def kind
      return :student_ranking if individual?

      metric == 'growth' ? GROWTH_TYPES.fetch(dimension, :growth) : :compare
    end

    def individual?
      dimension == 'student'
    end

    def metric
      metrics.first
    end

    def display_metrics
      individual? ? metrics : (metrics + ['students']).uniq
    end

    private

    def selected_metrics(plan)
      primary = option!(plan, 'metric', METRICS)
      extras = plan.fetch('additional_metrics', [])
      raise Unsupported, 'The report contains an unsupported metric.' unless extras.is_a?(Array) && extras.size <= METRICS.size && (extras - METRICS).empty?

      [primary, *extras].uniq
    end

    def default_partition
      return 'organization' if individual?
      return 'country' if dimension != 'country' && (metric == 'score' || dimension == 'year')

      'overall'
    end

    def validate_limit!(maximum)
      return if limit.is_a?(Integer) && limit.between?(1, maximum)

      raise Unsupported, "Choose between 1 and #{maximum} report rows."
    end

    def apply_format(plan)
      @summary_style = option!(plan, 'summary_style', %w[brief detailed bullets])
      request = plan['format_request']
      @format_request = request.squish if request.is_a?(String) && request.length <= 300 && !UNSAFE.match?(request)
      @chart = plan['chart'] if %w[bar_chart column_chart line_chart].include?(plan['chart'])
      @csv = !individual? && plan['csv'] != false
    end

    def validate_partition!
      allowed = { 'overall' => DIMENSIONS, 'country' => DIMENSIONS - ['country'],
                  'organization' => %w[chapter group year skill student], 'chapter' => %w[group year skill student],
                  'group' => %w[year skill student] }
      return if allowed.fetch(rank_within, []).include?(dimension)

      raise Unsupported, 'Choose a ranking level above the items being ranked.'
    end

    def validate_metrics!
      raise Unsupported, 'Student counts are available only for aggregate reports.' if individual? && metrics.include?('students')
      raise Unsupported, 'Attendance is tracked per lesson. Remove the skill filter or grouping.' if metrics.include?('attendance') && (dimension == 'skill' || skill_names.any?)

      @filters.validate_breakdown!(metrics, individual?)
    end

    def option!(plan, key, choices)
      value = plan[key]
      return value if choices.include?(value)

      raise Unsupported, 'The report contains an unsupported option.'
    end
  end
end

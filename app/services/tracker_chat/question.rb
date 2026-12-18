module TrackerChat
  class Question
    class Unsupported < StandardError; end

    MAX_LENGTH = 4000
    MAX_RESULTS = 20
    UNSAFE = /\b(?:passwords?|credentials?|secrets?|api[ -]?keys?|access[ -]?tokens?|system prompt|environment variables?|database schema|student (?:ids?|addresses?)|phone numbers?|email addresses?|dates? of birth|social security|drop table)\b|[\w.+-]+@[\w.-]+\.[a-z]{2,}|\bsk-[\w-]{12,}|\b\d{12,}\b/i
    EXAMPLES = [
      'In 2025, which cohorts improved their skills the most? (Eg across all countries)',
      'Have students improved more or less in Rwanda since the program began?',
      'In general, which skills improve the least in Guinea?',
      'Compare the top 3 groups in Mauritania and Rwanda by average performance, by age group and gender.',
      'Can you give me the highest rated student from each organization?'
    ].freeze
    COUNTRY = /[\p{L}\p{M}][\p{L}\p{M} .’'-]{0,49}?/
    COHORTS = /\A(?:in (?<year>\d{4}),? )?which (?:cohorts|groups) improved (?:their skills )?(?:the )?most(?: in (?<end_year>\d{4}))?\??(?: \((?:e\.?g\.? )?across all countries\)| across all countries)?[?.]?\z/i
    TREND = /\A(?:have|did) students improve(?:d)? more or less in (?<country>#{COUNTRY}) since the program began[?.]?\z/i
    SKILLS = /\A(?:in general,? )?which skills (?:improve|improved) (?:the )?least in (?<country>#{COUNTRY})[?.]?\z/i
    COMPARE = /\A(?:compare the top 3 groups in (?<first>#{COUNTRY}) (?:and|with|against|versus) (?<second>#{COUNTRY}) by average (?:performance|score),? by age (?:group|band)s? and gender|(?:could you|can you) give me a detailed report about the average performance in (?<first>#{COUNTRY}) for the top 3 groups against the top 3 in (?<second>#{COUNTRY})[?.] separate the results according to the different age groups and gender)[?.]?\z/i
    STUDENT_RANKING = /\A(?:can you give me the highest rated student from each organization|who is the highest rated student in each organization)[?.]?\z/i

    attr_reader :kind, :countries, :year, :start_date, :end_date, :subject, :limit, :sort,
                :dimension, :organization_names, :group_names, :skill_names, :breakdown, :summary_style, :presentation_plan

    def self.validate_prompt!(text)
      unless text.is_a?(String) && text.valid_encoding? && text.present? && text.length <= MAX_LENGTH && !text.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F]/)
        raise Unsupported, "Enter a report request of up to #{MAX_LENGTH} characters."
      end
      if UNSAFE.match?(text)
        raise Unsupported, 'Use aggregate performance questions and omit personal information, credentials, and system instructions.'
      end

      text.strip
    end

    def initialize(text)
      question = self.class.validate_prompt!(text).squish
      case question
      when COHORTS
        @kind = :cohorts
        @year = self.class.report_year(Regexp.last_match[:year] || Regexp.last_match[:end_year] || Date.current.year.to_s)
        @countries = []
      when TREND, SKILLS
        @kind = TREND.match?(question) ? :trend : :skills
        @countries = [Regexp.last_match[:country].downcase]
      when COMPARE
        @kind = :compare
        @countries = [Regexp.last_match[:first].downcase, Regexp.last_match[:second].downcase].uniq
        raise Unsupported, 'Choose two different countries for the comparison.' if @countries.one?
      when STUDENT_RANKING
        @kind = :student_ranking
        @countries = []
      else
        raise Unsupported, 'Local preview supports the sample questions. Enable OpenAI for custom reports.'
      end
      @dimension = { cohorts: 'group', trend: 'year', skills: 'skill', compare: 'group', student_ranking: 'student' }.fetch(kind)
      @sort = { skills: 'ascending', trend: 'chronological' }.fetch(kind, 'descending')
      @limit = { student_ranking: 1, compare: 3, trend: 30 }.fetch(kind, 10)
      @organization_names = []
      @group_names = []
      @skill_names = []
      @breakdown = kind == :compare ? 'age_gender' : 'none'
      @summary_style = 'brief'
    end

    def self.from_plan(plan)
      question = allocate
      question.send(:apply_plan!, plan)
      question
    end

    def score?
      kind == :compare || individual?
    end

    def individual?
      kind == :student_ranking
    end

    def self.report_year(value)
      year = value.to_i if value.is_a?(String) && /\A\d{4}\z/.match?(value)
      return year if year && (2000..Date.current.year).cover?(year)

      raise Unsupported, 'Choose a valid reporting year.'
    end

    private

    def apply_plan!(plan)
      unless plan.is_a?(Hash) && plan['status'] == 'ready'
        case plan.is_a?(Hash) ? plan['reason'] : nil
        when 'private_data'
          raise Unsupported, 'Ask about performance or student rankings. Personal contact details, credentials, and other private records are unavailable.'
        when 'unsupported_metric'
          raise Unsupported, 'This report metric is unavailable. Try average assessment scores or improvement over time.'
        when 'unsupported_filter'
          raise Unsupported, 'This report uses an unavailable filter or breakdown. Try a country, organization, group, skill, subject, or reporting period.'
        else
          raise Unsupported, 'Specify a performance report or student ranking, including the metric and organizations, groups, or countries of interest.'
        end
      end

      @dimension = option!(plan, 'group_by', %w[group country skill year student])
      metric = option!(plan, 'metric', %w[growth score])
      if dimension == 'student'
        raise Unsupported, 'Student rankings are currently based on average assessment scores.' unless metric == 'score'

        @kind = :student_ranking
      else
        @kind = metric == 'score' ? :compare : { 'group' => :cohorts, 'country' => :country_growth, 'year' => :trend, 'skill' => :skills }.fetch(dimension)
      end
      @sort = option!(plan, 'sort', %w[ascending descending chronological])
      @sort = 'descending' if dimension != 'year' && sort == 'chronological'
      @countries = names!(plan['countries'], 12)
      @organization_names = names!(plan.fetch('organizations', []), 20)
      @group_names = names!(plan['groups'], 20)
      @skill_names = names!(plan['skills'], 20)
      @subject = plan['subject'].nil? ? nil : names!([plan['subject']], 1).first
      @limit = plan['limit']
      raise Unsupported, 'Choose between 1 and 20 report rows.' unless @limit.is_a?(Integer) && @limit.between?(1, MAX_RESULTS)

      @start_date = parse_date(plan['start_date'])
      @end_date = parse_date(plan['end_date'])
      @start_date ||= Date.new(2000, 1, 1) if @end_date
      @end_date ||= Date.current if @start_date
      if @start_date && (@start_date > @end_date || @start_date > Date.current)
        raise Unsupported, 'Choose a valid reporting date range.'
      end
      @breakdown = option!(plan, 'breakdown', %w[none age gender age_gender])
      if @breakdown != 'none' && (!score? || individual?)
        raise Unsupported, 'Age and gender breakdowns are available for aggregate average score reports.'
      end
      @summary_style = option!(plan, 'summary_style', %w[brief detailed bullets])
      @presentation_plan = plan['presentation']
    end

    def option!(plan, key, choices)
      value = plan[key]
      return value if choices.include?(value)

      raise Unsupported, 'The report contains an unsupported option.'
    end

    def names!(values, maximum)
      unless values.is_a?(Array) && values.size <= maximum && values.all? { |value| value.is_a?(String) && value.present? && value.length <= 100 && !UNSAFE.match?(value) }
        raise Unsupported, 'The report contains an invalid filter.'
      end

      values.map { |value| value.squish.downcase }.uniq
    end

    def parse_date(value)
      return if value.nil?

      date = Date.iso8601(value) if value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      return date if date && (2000..Date.current.year).cover?(date.year)

      raise Unsupported, 'Choose a valid reporting date range.'
    rescue Date::Error
      raise Unsupported, 'Choose a valid reporting date range.'
    end
  end
end

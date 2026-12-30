module TrackerChat
  # Offline preview translates the sample questions into the same plans used by the API.
  class PreviewPlan
    COUNTRY = /[\p{L}\p{M}][\p{L}\p{M} .’'-]{0,49}?/
    COHORTS = /\A(?:in (?<year>\d{4}),? )?which (?:cohorts|groups) improved (?:their skills )?(?:the )?most(?: in (?<end_year>\d{4}))?\??(?: \((?:e\.?g\.? )?across all countries\)| across all countries)?[?.]?\z/i
    TREND = /\A(?:have|did) students improve(?:d)? more or less in (?<country>#{COUNTRY}) since the program began[?.]?\z/i
    SKILLS = /\A(?:in general,? )?which skills (?:improve|improved) (?:the )?least in (?<country>#{COUNTRY})[?.]?\z/i
    COMPARE = /
      \A (?:
        compare\ the\ top\ 3\ groups\ in\ (?<first>#{COUNTRY})\ (?:and|with|against|versus)\ (?<second>#{COUNTRY})
        \ by\ average\ (?:performance|score),?\ by\ age\ (?:group|band)s?\ and\ gender
        |
        (?:could\ you|can\ you)\ give\ me\ a\ detailed\ report\ about\ the\ average\ performance\ in\ (?<first>#{COUNTRY})
        \ for\ the\ top\ 3\ groups\ against\ the\ top\ 3\ in\ (?<second>#{COUNTRY})[?.]
        \ separate\ the\ results\ according\ to\ the\ different\ age\ groups\ and\ gender
      ) [?.]? \z
    /ix
    COUNTRY_WINNER = /\A#{Regexp.escape(Question::COUNTRY_RANKING)}[?.]?\z/i
    STUDENT_RANKING = /\A(?:can you give me the highest rated student from each organization|who is the highest rated student in each organization)[?.]?\z/i

    DEFAULTS = { status: 'ready', metric: 'growth', group_by: 'group', rank_within: 'overall', countries: [],
                 groups: [], skills: [], limit: 10, sort: 'descending', summary_style: 'brief', breakdown: 'none', chart: 'bar_chart' }.freeze

    def self.build(text)
      question = Question.validate_prompt!(text).squish
      DEFAULTS.merge(options(question)).stringify_keys
    end

    def self.options(question)
      case question
      when COHORTS then cohort(Regexp.last_match)
      when TREND then { group_by: 'year', rank_within: 'country', countries: [Regexp.last_match[:country]], sort: 'chronological', limit: 30 }
      when SKILLS then { group_by: 'skill', countries: [Regexp.last_match[:country]], sort: 'ascending' }
      when COMPARE then comparison(Regexp.last_match)
      when COUNTRY_WINNER then ranking('country', 'lessons')
      when STUDENT_RANKING then ranking('organization', 'marks')
      else raise Question::Unsupported, 'Local preview supports the sample questions. Enable OpenAI for custom reports.'
      end
    end

    def self.cohort(match)
      year = (match[:year] || match[:end_year] || Date.current.year).to_i
      raise Question::Unsupported, 'Choose a valid reporting year.' unless (2000..Date.current.year).cover?(year)

      { start_date: "#{year}-01-01", end_date: "#{year}-12-31" }
    end

    def self.comparison(match)
      countries = match.values_at(:first, :second).map(&:downcase)
      raise Question::Unsupported, 'Choose two different countries for the comparison.' if countries.uniq.one?

      { metric: 'score', rank_within: 'country', countries:, breakdown: 'age_gender', limit: 3 }
    end

    def self.ranking(parent, extra)
      { group_by: 'student', metric: 'score', additional_metrics: [extra], rank_within: parent, limit: 1, chart: nil, csv: false }
    end
  end
end

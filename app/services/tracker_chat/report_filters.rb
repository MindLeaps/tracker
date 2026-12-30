module TrackerChat
  class ReportFilters
    Unsupported = Question::Unsupported
    attr_reader :countries, :organization_names, :chapter_names, :group_names, :skill_names, :subject,
                :start_date, :end_date, :breakdown, :age_band, :gender

    def initialize(plan)
      @countries = names!(plan['countries'], 12)
      @organization_names = names!(plan.fetch('organizations', []), 20)
      @chapter_names = names!(plan.fetch('chapters', []), 20)
      @group_names = names!(plan['groups'], 20)
      @skill_names = names!(plan['skills'], 20)
      @subject = plan['subject'].nil? ? nil : names!([plan['subject']], 1).first
      apply_dates(plan)
      apply_demographics(plan)
    end

    def validate_breakdown!(metrics, individual)
      return if breakdown == 'none' || (!individual && (metrics - %w[score students]).empty?)

      raise Unsupported, 'Demographics are available for aggregate scores and student counts only.'
    end

    private

    def apply_dates(plan)
      @start_date = parse_date(plan['start_date'])
      @end_date = parse_date(plan['end_date'])
      return unless start_date || end_date

      @start_date ||= Date.new(2000, 1, 1)
      @end_date ||= Date.current
      raise Unsupported, 'Choose a valid reporting date range.' if start_date > [end_date, Date.current].min
    end

    def apply_demographics(plan)
      @age_band = plan['age_band']
      @gender = plan['gender']
      @breakdown = plan['breakdown']
      validate_options!
      return unless age_band || gender

      filters = []
      filters << 'age' if age_band
      filters << 'gender' if gender
      raise Unsupported, 'Choose a single demographic filter or request the full breakdown.' unless breakdown == 'none' || (breakdown.split('_') - filters).empty?

      @breakdown = filters.join('_')
    end

    def validate_options!
      raise Unsupported, 'Invalid age band.' unless age_band.nil? || Question::AGE_BANDS.include?(age_band)
      raise Unsupported, 'Invalid gender.' unless gender.nil? || Question::GENDERS.include?(gender)
      raise Unsupported, 'Invalid breakdown.' unless %w[none age gender age_gender].include?(breakdown)
    end

    def valid_name?(value)
      value.is_a?(String) && value.present? && value.length <= 100 && !Question::UNSAFE.match?(value)
    end

    def names!(values, maximum)
      raise Unsupported, 'The report contains an invalid filter.' unless values.is_a?(Array) && values.size <= maximum && values.all? { |value| valid_name?(value) }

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

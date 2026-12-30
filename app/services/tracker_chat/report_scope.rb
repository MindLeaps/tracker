module TrackerChat
  # Shared access and lesson filters for graded records and attendance denominators.
  class ReportScope
    ENTITY = {
      'country' => '0', 'organization' => 'organizations.id', 'chapter' => 'chapters.id',
      'group' => 'groups.id', 'year' => 'EXTRACT(YEAR FROM lessons.date)::int',
      'skill' => 'skills.id', 'student' => 'students.id'
    }.freeze

    attr_reader :question, :period

    def initialize(question, organizations, student_scope)
      @question = question
      @organizations = organizations
      @student_scope = student_scope
      raise Question::Unsupported, 'Student rankings require authorized access to student records.' if question.individual? && student_scope.nil?

      apply_organization_filter!
      @countries = organization_countries
      validate_countries!
      @subject = requested_subject
      @period = (question.start_date || Date.new(2000, 1, 1))..[question.end_date, Date.current].compact.min
    end

    def broad?
      @subject.blank? && (period.end - period.begin) > 366
    end

    def apply(relation)
      relation = relation.where(organizations: { id: @organizations.select(:id), deleted_at: nil })
                         .where(lessons: { date: period, deleted_at: nil }, groups: { deleted_at: nil }, chapters: { deleted_at: nil })
                         .where(students: { deleted_at: nil }, subjects: { deleted_at: nil })
                         .where('students.organization_id = organizations.id AND subjects.organization_id = organizations.id')
      relation = relation.where(students: { id: @student_scope.select(:id) }) if question.individual?
      bucket = ENTITY.fetch(question.rank_within, '0')
      filter_names(relation).select(country_column, "#{bucket} AS bucket", "#{ENTITY.fetch(question.dimension)} AS entity",
                                    'students.id AS student_id', 'lessons.id AS lesson_id')
    end

    def selected_countries
      return question.countries if question.countries.any?
      return @countries.values.uniq if [question.dimension, question.rank_within].include?('country')

      []
    end

    private

    def filter_names(relation)
      relation = relation.where('LOWER(BTRIM(subjects.subject_name)) = ?', @subject) if @subject
      relation = relation.where('LOWER(BTRIM(chapters.chapter_name)) IN (?)', question.chapter_names) if question.chapter_names.any?
      relation = relation.where('LOWER(BTRIM(groups.group_name)) IN (?)', question.group_names) if question.group_names.any?
      relation
    end

    def requested_subject
      return unless question.subject

      names = Subject.where(organization_id: @organizations.select(:id), deleted_at: nil).distinct.pluck(:subject_name)
      match = names.find { |name| name.squish.casecmp?(question.subject) }
      raise Question::Unsupported, 'The requested subject is unavailable. Check its name and your organization access.' unless match

      match.strip.downcase
    end

    def validate_countries!
      raise Question::Unsupported, 'This report is unavailable for one or more requested countries.' if (question.countries - @countries.values).any?
      return if question.countries.empty? && [question.dimension, question.rank_within].exclude?('country')

      ids = @countries.filter_map { |id, country| id if selected_countries.include?(country) }
      @organizations = @organizations.where(id: ids)
    end

    def apply_organization_filter!
      return if question.organization_names.empty?

      matches = @organizations.pluck(:id, :organization_name).select do |_, name|
        question.organization_names.include?(name.squish.downcase)
      end
      raise Question::Unsupported, 'This report is unavailable for one or more requested organizations.' if (question.organization_names - matches.map { |_, name| name.squish.downcase }).any?

      @organizations = @organizations.where(id: matches.map(&:first))
    end

    def organization_countries
      overrides = JSON.parse(ENV.fetch('TRACKER_CHAT_LEGACY_COUNTRIES', '{}'))
      raise Question::Unsupported, 'The organization country mapping is invalid.' unless overrides.is_a?(Hash)

      iso_countries = I18nData.countries
      @organizations.pluck(:id, :mlid, :country, :country_code).each_with_object({}) do |(id, mlid, country, code), map|
        name = country.presence || iso_countries[code.to_s.upcase] || iso_countries[overrides[mlid].to_s.upcase]
        map[id] = name.squish.downcase if name.present?
      end
    rescue JSON::ParserError
      raise Question::Unsupported, 'The organization country mapping is invalid.'
    end

    def country_column
      return Arel.sql("''::text AS country") if @countries.empty? || (question.dimension == 'year' && question.rank_within == 'overall')

      names = Arel::Nodes::Case.new(Organization.arel_table[:id])
      @countries.each { |id, country| names.when(id).then(country) }
      names.else('').as('country')
    end
  end
end

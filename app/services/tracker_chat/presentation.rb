module TrackerChat
  class Presentation
    FIELDS = %w[organization country label rank age_band gender value student_count assessment_count].freeze
    CATEGORY_FIELDS = %w[organization country label rank age_band gender].freeze
    NUMBER_FIELDS = %w[value student_count assessment_count].freeze
    BLOCK_TYPES = %w[summary table list highlights bar_chart column_chart line_chart].freeze
    SCOPES = %w[all overall breakdowns].freeze
    DEFAULT_COLUMNS = {
      'organization' => 'Organization', 'country' => 'Country', 'rank' => 'Rank',
      'age_band' => 'Age band', 'gender' => 'Gender', 'student_count' => 'Students assessed',
      'assessment_count' => 'Recorded marks'
    }.freeze
    SCHEMA = {
      type: 'object', additionalProperties: false,
      properties: {
        title: { type: %w[string null] }, csv: { type: 'boolean' }, summary_focus: { type: %w[string null] },
        sections: {
          type: 'array', items: {
            type: 'object', additionalProperties: false,
            properties: {
              type: { type: 'string', enum: BLOCK_TYPES }, heading: { type: %w[string null] },
              columns: { type: 'array', items: { type: 'object', additionalProperties: false,
                                                properties: { field: { type: 'string', enum: FIELDS }, heading: { type: %w[string null] } },
                                                required: %w[field heading] } },
              label_field: { type: 'string', enum: CATEGORY_FIELDS },
              value_field: { type: 'string', enum: NUMBER_FIELDS },
              series_field: { type: 'string', enum: ['none'] + CATEGORY_FIELDS },
              rows: { type: 'string', enum: SCOPES }, limit: { type: 'integer' }
            }, required: %w[type heading columns label_field value_field series_field rows limit]
          }
        }
      }, required: %w[title csv summary_focus sections]
    }.freeze

    attr_reader :report, :summary, :title, :sections, :fields

    def self.summary_requested?(question)
      plan = question.presentation_plan
      return true unless plan.is_a?(Hash) && plan['sections'].is_a?(Array)

      types = plan['sections'].first(8).filter_map { |section| section['type'] if section.is_a?(Hash) && BLOCK_TYPES.include?(section['type']) }
      types.empty? || types.include?('summary')
    end

    def self.summary_focus(question)
      plan = question.presentation_plan
      focus = plan['summary_focus'] if plan.is_a?(Hash)
      focus.squish if focus.is_a?(String) && focus.length <= 300 && !Question::UNSAFE.match?(focus)
    end

    def initialize(report:, summary:)
      @report = report
      @summary = summary
      @fields = FIELDS.select { |field| report.rows.any? { |row| row.key?(field) } }
      plan = report.question.presentation_plan
      @title = clean_text(plan['title'], 100) || report.title if plan.is_a?(Hash)
      @title ||= report.title
      @csv = !report.question.individual? && (!plan.is_a?(Hash) || plan['csv'] != false)
      @sections = normalize_sections(plan.is_a?(Hash) ? plan['sections'] : nil)
      @sections = default_sections if @sections.empty?
      if report.question.individual? && @sections.all? { |section| section[:type] == 'summary' }
        @sections += normalize_sections([{ 'type' => 'list', 'rows' => 'all', 'columns' => [] }])
      end
    end

    def csv?
      @csv && report.rows.any?
    end

    def narrative_parts
      return summary if summary.is_a?(Array)

      [{ type: 'paragraph', text: summary.to_s }]
    end

    def heading(field)
      return report.metric if field == 'value'
      return report.question.dimension.capitalize if field == 'label'

      DEFAULT_COLUMNS.fetch(field)
    end

    def numeric?(field)
      NUMBER_FIELDS.include?(field) || field == 'rank'
    end

    def display_value(row, field)
      value = row[field]
      return %w[age_band gender].include?(field) ? 'All' : '—' if value.nil?
      return value.titleize if field == 'country' || (field == 'label' && report.question.dimension == 'country')
      return value.humanize if field == 'gender'

      value.to_s
    end

    def context
      question = report.question
      period = if question.start_date
                 "#{question.start_date} – #{[question.end_date, Date.current].min}"
               else
                 report.year || 'All recorded years'
               end
      locations = [question.countries.map(&:titleize).presence&.join(' and '),
                   question.organization_names.map(&:titleize).presence&.join(' and ')].compact
      [report.subject || 'All subjects', period, *(locations.presence || ['All accessible organizations'])].join(' · ')
    end

    def notes
      if report.question.individual?
        ["Ranks are calculated separately for each organization using each student's average recorded mark. Ties are ordered by recorded mark count, then by student ID.",
         'Identifiable rankings are calculated and displayed within Tracker. Students without assessment marks are omitted.']
      else
        method = if report.question.score?
                   'Each assessed student contributes one average score per result. Country comparisons use shared subjects and skills with matching mark scales. Age is measured at the end of the report period.'
                 else
                   text = "Change uses each student's first and last marks in the same group, subject, and skill, then averages student changes."
                   report.question.dimension == 'year' ? "#{text} Each year uses assessments from that calendar year." : text
                 end
        notices = [method, 'Results with fewer than five assessed students are hidden. Some larger breakdowns are also hidden when showing them would expose a small group through subtraction.']
        if report.question.score? && report.question.countries.size > 1 && report.rows.pluck('country').compact.uniq.size < report.question.countries.size
          notices << 'Some requested countries have too few comparable assessments to appear.'
        end
        notices
      end
    end

    def rows_for(section)
      case section[:rows]
      when 'overall' then report.rows.reject { |row| breakdown?(row) }
      when 'breakdowns' then report.rows.select { |row| breakdown?(row) }
      else report.rows
      end
    end

    def contextual_label(row, field)
      label = display_value(row, field)
      context = if report.question.individual?
                  %w[organization label].reject { |key| key == field }
                else
                  %w[country label].reject { |key| key == field || (field == 'country' && report.question.dimension == 'country') }
                end
      [*context.filter_map { |key| display_value(row, key) if row[key].present? }, label].uniq.join(' · ')
    end

    def chart_data(section)
      groups = rows_for(section).group_by do |row|
        next 'Overall' unless breakdown?(row)

        case section[:series_field]
        when 'gender' then row['age_band'] || 'Demographic results'
        when 'age_band' then row['gender'] || 'Demographic results'
        else breakdown_name(row)
        end
      end
      groups.transform_values do |rows|
        chart_series(rows, section)
      end
    end

    private

    def breakdown?(row)
      row['age_band'].present? || row['gender'].present?
    end

    def breakdown_name(row)
      row.values_at('age_band', 'gender').compact.join(' · ').presence
    end

    def clean_text(value, maximum)
      return unless value.is_a?(String) && value.length <= maximum

      value.squish.presence
    end

    def normalize_sections(items)
      return [] unless items.is_a?(Array)

      sections = items.first(8).filter_map do |item|
        next unless item.is_a?(Hash) && BLOCK_TYPES.include?(item['type'])
        next if item['type'] == 'summary' && summary.blank?

        section = {
          type: item['type'], heading: clean_text(item['heading'], 80), columns: normalize_columns(item['columns']),
          label_field: select_field(item['label_field'], CATEGORY_FIELDS, 'label'),
          value_field: select_field(item['value_field'], NUMBER_FIELDS, 'value'),
          series_field: select_field(item['series_field'], CATEGORY_FIELDS, nil),
          rows: SCOPES.include?(item['rows']) ? item['rows'] : 'all',
          limit: item['limit'].is_a?(Integer) ? item['limit'].clamp(1, 30) : 12
        }
        section[:series_field] = nil if section[:series_field] == section[:label_field] || report.question.individual?
        section
      end
      summary_found = false
      sections.reject do |section|
        next false unless section[:type] == 'summary'

        duplicate = summary_found
        summary_found = true
        duplicate
      end
    end

    def select_field(value, allowed, fallback)
      fields.include?(value) && allowed.include?(value) ? value : fallback
    end

    def normalize_columns(columns)
      selected = if columns.is_a?(Array)
                   columns.filter_map do |column|
                     next unless column.is_a?(Hash) && fields.include?(column['field'])

                     { field: column['field'], heading: clean_text(column['heading'], 60) || heading(column['field']) }
                   end.uniq { |column| column[:field] }
                 else
                   []
                 end
      return default_columns if selected.empty?

      if report.question.individual?
        required = %w[organization label rank value]
        selected = required.filter_map { |field| { field:, heading: heading(field) } if fields.include?(field) && selected.none? { |column| column[:field] == field } } + selected
      end
      selected
    end

    def default_columns
      fields.map { |field| { field:, heading: heading(field) } }
    end

    def default_sections
      types = report.question.individual? ? %w[summary table] : %w[summary bar_chart table]
      normalize_sections(types.map do |type|
        { 'type' => type, 'heading' => type == 'summary' ? 'Summary' : nil, 'columns' => [], 'rows' => 'all', 'limit' => 12 }
      end)
    end

    def chart_series(rows, section)
      label_field = section[:label_field]
      value_field = section[:value_field]
      series_field = section[:series_field]
      if series_field && rows.map { |row| [row[label_field], row[series_field]] }.uniq.size == rows.size
        labels = rows.map { |row| display_value(row, label_field) }.uniq
        labels.sort! if report.question.dimension == 'year' && label_field == 'label'
        labels = labels.first(section[:limit])
        datasets = rows.group_by { |row| display_value(row, series_field) }.first(12).map do |name, items|
          values = items.to_h { |row| [display_value(row, label_field), row[value_field]&.to_f] }
          { label: name, data: labels.map { |label| values[label] } }
        end
      else
        rows = rows.first(section[:limit])
        labels = rows.map { |row| contextual_label(row, label_field) }
        datasets = [{ label: heading(value_field), data: rows.map { |row| row[value_field]&.to_f } }]
      end
      { labels:, datasets: }
    end
  end
end

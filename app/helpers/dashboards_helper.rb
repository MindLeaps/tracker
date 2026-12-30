module DashboardsHelper
  ANSWER_TAGS = %w[p strong em h3 h4 ul ol li table thead tbody tr th td caption br].freeze

  def tracker_answer(fragment)
    return if fragment.blank?

    answer = sanitize(fragment, tags: ANSWER_TAGS, attributes: [])
    answer if strip_tags(answer).present?
  end

  def tracker_chart_data(report)
    report.rows.group_by do |row|
      row.values_at('age_band', 'gender').compact.join(' · ').presence || 'Overall'
    end.transform_values do |rows|
      report.question.dimension == 'year' ? yearly_series(report, rows) : category_series(report, rows)
    end
  end

  private

  def yearly_series(report, rows)
    years = rows.pluck('label').uniq.sort
    series = rows.group_by { |row| row['partition_label'] || row['country'] }.map do |country, values|
      scores = values.to_h { |row| [row['label'], row['value'].to_f] }
      { label: country&.titleize || report.metric, data: scores.values_at(*years) }
    end
    { labels: years, datasets: series }
  end

  def category_series(report, rows)
    labels = rows.map { |row| [row['organization'], report.row_label(row)].compact.join(' · ') }
    { labels:, datasets: [{ label: report.metric, data: rows.pluck('value').map(&:to_f) }] }
  end
end

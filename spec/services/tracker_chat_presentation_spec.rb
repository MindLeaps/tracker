require 'rails_helper'

RSpec.describe TrackerChat::Presentation do
  let(:base_plan) do
    { 'status' => 'ready', 'metric' => 'growth', 'group_by' => 'year', 'countries' => ['Rwanda', 'Guinea'],
      'groups' => [], 'skills' => [], 'subject' => nil, 'start_date' => nil, 'end_date' => nil,
      'sort' => 'chronological', 'limit' => 10, 'breakdown' => 'none', 'summary_style' => 'detailed' }
  end

  it 'builds a model-selected line chart with separate series and preserves section order' do
    layout = { 'title' => 'Progress over time', 'csv' => false, 'sections' => [
      { 'type' => 'line_chart', 'heading' => 'Annual change', 'label_field' => 'label', 'series_field' => 'country', 'value_field' => 'value', 'limit' => 2 },
      { 'type' => 'summary', 'heading' => 'Findings' }, { 'type' => 'highlights', 'heading' => 'Key numbers' }
    ] }
    question = TrackerChat::Question.from_plan(base_plan.merge('presentation' => layout))
    rows = [
      { 'country' => 'rwanda', 'label' => '2024', 'value' => 1, 'student_count' => 7 },
      { 'country' => 'rwanda', 'label' => '2025', 'value' => 2, 'student_count' => 6 },
      { 'country' => 'guinea', 'label' => '2024', 'value' => 3, 'student_count' => 9 }
    ]
    report = instance_double(TrackerChat::Report, question:, rows:, metric: 'Average change (points)', title: 'Default title')
    presentation = described_class.new(report:, summary: [{ type: 'heading', text: 'Notes' }])

    expect(presentation.title).to eq 'Progress over time'
    expect(presentation.sections.pluck(:type)).to eq %w[line_chart summary highlights]
    expect(presentation.chart_data(presentation.sections.first)['Overall']).to eq({ labels: %w[2024 2025], datasets: [
      { label: 'Rwanda', data: [1.0, 2.0] }, { label: 'Guinea', data: [3.0, nil] }
    ] })
    expect(presentation).not_to be_csv
  end

  it 'uses only published columns and keeps identifiable rankings inside Tracker' do
    layout = { 'title' => 'Ranking', 'csv' => true, 'sections' => [
      { 'type' => 'table', 'columns' => [{ 'field' => 'student_id' }, { 'field' => 'label', 'heading' => 'Student' }] }
    ] }
    question = TrackerChat::Question.from_plan(base_plan.merge('group_by' => 'student', 'metric' => 'score', 'presentation' => layout))
    rows = [{ 'organization' => 'Example organization', 'country' => 'rwanda', 'student_id' => 47,
              'label' => 'Example student', 'rank' => 1, 'value' => 5, 'assessment_count' => 8 }]
    report = instance_double(TrackerChat::Report, question:, rows:, metric: 'Average score', title: 'Ranking')
    presentation = described_class.new(report:, summary: nil)

    expect(presentation.sections.first[:columns].pluck(:field)).to contain_exactly('organization', 'rank', 'value', 'label')
    expect(presentation.fields).not_to include('student_id')
    expect(presentation).not_to be_csv
  end

  it 'falls back to supported sections when the model returns an unknown renderer' do
    question = TrackerChat::Question.from_plan(base_plan.merge('presentation' => { 'sections' => [{ 'type' => 'custom_html' }] }))
    report = instance_double(TrackerChat::Report, question:, rows: [{ 'label' => '2025', 'value' => 1 }], metric: 'Average change (points)', title: 'Trend')
    expect(described_class.new(report:, summary: 'Summary').sections.pluck(:type)).to eq %w[summary bar_chart table]
  end
end

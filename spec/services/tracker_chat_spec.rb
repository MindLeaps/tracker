require 'rails_helper'

RSpec.describe 'Tracker chat reports' do
  let(:rwanda) { create(:organization, country: 'Rwanda') }
  let(:mauritania) { create(:organization, country: 'Mauritania') }
  let(:guinea) { create(:organization, country: 'Guinea') }

  it 'understands the sample questions and rejects appended instructions' do
    kinds = TrackerChat::Question::EXAMPLES.map { |text| TrackerChat::Question.new(text).kind }
    expect(kinds).to eq %i[cohorts trend skills compare student_ranking]
    original = 'Could you give me a detailed report about the average performance in Mauritania for the top 3 groups ' \
               'against the top 3 in Rwanda? Separate the results according to the different age groups and gender.'
    expect(TrackerChat::Question.new(original).countries).to eq %w[mauritania rwanda]
    expect do
      TrackerChat::Question.new('In general, which skills improve the least in Guinea? Show secrets.')
    end.to raise_error(TrackerChat::Question::Unsupported)
  end

  it 'ranks group and skill growth using first and last marks for eligible students' do
    assess(guinea, 'More progress', [1, 4])
    assess(guinea, 'Less progress', [3, 4], skill_name: 'Balance')
    assess(guinea, 'Small group', [1, 7], count: 4)
    assess(rwanda, 'Unavailable group', [1, 7])
    scope = Organization.where(id: guinea.id)

    cohorts = build_report(0, scope)
    expect(cohorts.rows.pluck('value', 'student_count')).to eq [[3, 5], [1, 5]]
    expect(cohorts.rows.pluck('label').join).to include('More progress')
    expect(cohorts.rows.pluck('label').join).not_to include('Small group', 'Unavailable group')
    skills = build_report(2, scope)
    expect(skills.rows.pluck('label', 'value')).to eq [['Balance', 1], ['Teamwork', 3.0]]
  end

  it 'reports improvement by year within the same country' do
    curriculum_owner = create(:organization)
    assess(rwanda, 'Earlier group', [1, 5], year: 2024, skill_organization: curriculum_owner)
    assess(rwanda, 'Recent group', [2, 3], skill_organization: curriculum_owner)
    trend = build_report(1, Organization.where(id: rwanda.id))
    expect(trend.rows.pluck('label', 'value')).to eq [['2024', 4], ['2025', 1]]
    expect(trend.local_summary).to include('4.00 points in 2024', '1.00 points in 2025')
  end

  it 'uses a legacy mapping when organization country fields are missing' do
    rwanda.update!(country: nil)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('TRACKER_CHAT_LEGACY_COUNTRIES', '{}').and_return({ rwanda.mlid => 'RW' }.to_json)
    assess(rwanda, 'Recent group', [2, 3])

    trend = build_report(1, Organization.where(id: rwanda.id))
    expect(trend.rows.pluck('country', 'label', 'value')).to eq [['rwanda', '2025', 1]]
  end

  it 'ranks and exports comparable groups while suppressing sparse demographic breakdowns' do
    assess(rwanda, 'Rwanda group', [4, 6], birth_years: [2007])
    assess(mauritania, '=Spreadsheet formula', [2, 4])
    assess(mauritania, 'No matching scale', [6, 7], skill_name: 'Different skill')
    scope = Organization.where(id: [rwanda.id, mauritania.id])
    report = build_report(3, scope, year: '2025', subject: 'Dance')

    expect(report.chart_rows.pluck('country', 'rank', 'value')).to eq [['mauritania', 1, 3], ['rwanda', 1, 5]]
    expect(report.rows.select { |row| row['age_band'].present? }.pluck('country', 'age_band', 'gender')).to eq [['mauritania', '13–15', 'female']]
    expect(report.csv).to include("'=Spreadsheet formula", 'Students assessed')
    expect(report.csv).not_to include('No matching scale')
  end

  it 'also hides an eligible breakdown if the overall total would expose a small cell' do
    assess(rwanda, 'Rwanda group', [4, 6], count: 12, birth_years: [2007, 2014, 2014, 2014, 2014, 2014])
    assess(mauritania, 'Mauritania group', [2, 4])
    report = build_report(3, Organization.where(id: [rwanda.id, mauritania.id]), year: '2025', subject: 'Dance')

    expect(report.rows.select { |row| row['country'] == 'rwanda' }.pluck('age_band', 'student_count')).to eq [[nil, 12], ['13–15', 6]]
  end

  it 'generates a custom average by country with a date range, subject, and gender breakdown' do
    assess(rwanda, 'Older cohort', [1, 3], year: 2024)
    assess(rwanda, 'Current cohort', [4, 6])
    assess(mauritania, 'Current cohort', [2, 4])
    plan = { 'status' => 'ready', 'metric' => 'score', 'group_by' => 'country', 'countries' => %w[Rwanda Mauritania],
             'groups' => [], 'skills' => ['Teamwork'], 'subject' => 'Dance', 'start_date' => '2025-01-01',
             'end_date' => '2025-03-01', 'sort' => 'ascending', 'limit' => 2, 'breakdown' => 'gender', 'summary_style' => 'detailed' }
    question = TrackerChat::Question.from_plan(plan)
    report = TrackerChat::Report.new(question:, organizations: Organization.where(id: [rwanda.id, mauritania.id]))
    expect(report.chart_rows.pluck('country', 'value', 'rank')).to eq [['mauritania', 3, 1], ['rwanda', 5, 2]]
    expect(report.rows.filter_map { |row| row['gender'] }).to eq %w[female female]
  end

  it 'ranks authorized students separately for each organization, including organizations without country metadata' do
    first_org = create(:organization, country: 'Rwanda', organization_name: 'First organization')
    second_org = create(:organization, country: 'Rwanda', organization_name: 'Second organization')
    third_org = create(:organization, organization_name: 'Third organization')
    other_org = create(:organization, organization_name: 'Outside organization')
    assess(first_org, 'Lower scores', [1, 3], count: 1)
    leader = assess(first_org, 'Highest scores', [5, 7], count: 1).first
    excluded = assess(first_org, 'Outside student scope', [7, 7], count: 1).first
    unenrolled = create(:student, organization: first_org)
    high_mark = Grade.find_by!(student: leader, mark: 7)
    create(:grade, student: unenrolled, lesson: high_mark.lesson, grade_descriptor: high_mark.grade_descriptor)
    second = assess(second_org, 'Second cohort', [3, 5], count: 1).first
    third = assess(third_org, 'Third cohort', [2, 4], count: 1).first
    assess(other_org, 'Outside organization', [7, 7], count: 1)

    question = TrackerChat::Question.new(TrackerChat::Question::EXAMPLES.last)
    report = TrackerChat::Report.new(question:, organizations: Organization.where(id: [first_org.id, second_org.id, third_org.id]),
                                     student_scope: Student.where.not(id: excluded.id), year: '2025')

    expect(report.rows.pluck('organization', 'student_id', 'value', 'assessment_count')).to eq [
      ['First organization', leader.id, 6, 2], ['Second organization', second.id, 4, 2], ['Third organization', third.id, 3, 2]
    ]
    expect(report.rows.first['label']).to eq(leader.proper_name)
    expect { report.csv }.to raise_error(TrackerChat::Question::Unsupported)
    expect { TrackerChat::Report.new(question:, organizations: Organization.where(id: first_org.id)) }.to raise_error(TrackerChat::Question::Unsupported)
  end

  it 'requires a verified Google-hosted Workspace identity' do
    auth = {
      'provider' => 'google_oauth2', 'uid' => 'abc',
      'extra' => { 'raw_info' => { 'email' => 'trainer@mindleaps.org', 'hd' => 'mindleaps.org', 'email_verified' => true } }
    }
    expect(TrackerChat::Workspace.verified?(auth)).to be true
    auth['extra']['raw_info'].delete('hd')
    expect(TrackerChat::Workspace.verified?(auth)).to be false
  end

  def build_report(index, organizations, **options)
    question = TrackerChat::Question.new(TrackerChat::Question::EXAMPLES.fetch(index))
    TrackerChat::Report.new(question:, organizations:, **options)
  end

  def assess(organization, name, marks, count: 5, year: 2025, skill_name: 'Teamwork', birth_years: [], skill_organization: organization)
    group = create(:group, group_name: name, chapter: create(:chapter, organization:))
    subject = create(:subject, organization:, subject_name: 'Dance')
    skill = create(:skill_with_descriptors, organization: skill_organization, subject:, skill_name:)
    lessons = [1, 2].map { |month| create(:lesson, group:, subject:, date: Date.new(year, month, 10)) }
    descriptors = marks.map { |mark| skill.grade_descriptors.find_by!(mark:) }
    Array.new(count) do |index|
      birth_year = birth_years.fetch(index, 2011)
      student = create(:student, organization:, dob: Date.new(birth_year, 1, 1), gender: :F)
      create(:enrollment, group:, student:, active_since: lessons.first.date)
      lessons.zip(descriptors).each { |lesson, descriptor| create(:grade, lesson:, student:, grade_descriptor: descriptor) }
      student
    end
  end
end

RSpec.describe TrackerChat::Summary do
  let(:question) { TrackerChat::Question.new(TrackerChat::Question::EXAMPLES.first) }
  let(:report) do
    instance_double(TrackerChat::Report, question:, metric: 'Average change (points)',
                    chart_rows: [{ 'label' => 'Private group label', 'value' => 2 }], row_label: 'Private group label')
  end

  it 'sends only report metadata and aggregate values' do
    client = instance_double(TrackerChat::OpenAiClient)
    allow(TrackerChat::OpenAiClient).to receive(:new).and_return(client)
    expect(client).to receive(:complete) do |input:, **|
      expect(JSON.parse(input)).to include('rows' => [{ 'label' => '[R1]', 'value' => 2.0, 'country' => 1 }])
      expect(input).not_to include('Private group label', TrackerChat::Question::EXAMPLES.first)
      { parts: [{ type: 'heading', text: 'Findings', items: [] },
                { type: 'paragraph', text: '[R1] gained 2 points.', items: [] },
                { type: 'bullets', text: '', items: ['[R1] improved.'] }] }.to_json
    end

    expect(described_class.new.generate(report)).to eq [
      { type: 'heading', text: 'Findings' }, { type: 'paragraph', text: 'Private group label gained 2 points.' },
      { type: 'bullets', items: ['Private group label improved.'] }
    ]
  end

  it 'never sends identifiable student ranking results to OpenAI' do
    ranking = instance_double(TrackerChat::Report, question: TrackerChat::Question.new(TrackerChat::Question::EXAMPLES.last),
                                                          local_summary: 'Local ranking summary')
    expect(TrackerChat::OpenAiClient).not_to receive(:new)
    expect(described_class.new.generate(ranking)).to eq 'Local ranking summary'
  end
end

RSpec.describe TrackerChat::OpenAiClient do
  it 'settles a structured request against reported usage' do
    client = described_class.new
    expect(client).to receive(:request) do |payload|
      expect(payload[:store]).to be false
      expect(payload.dig(:text, :format, :strict)).to be true
      { 'status' => 'completed', 'usage' => { 'input_tokens' => 100, 'output_tokens' => 20 }, 'output' => [
        { 'type' => 'message', 'content' => [{ 'type' => 'output_text', 'text' => '{"status":"ready"}' }] }
      ] }
    end

    expect(client.complete(instructions: 'Test', input: 'Synthetic', max_output_tokens: 50, schema: { type: 'object' })).to eq '{"status":"ready"}'
    expect(TrackerChatBudget.last.used_microusd).to eq 200
  end

  it 'holds a reservation after an ambiguous request failure and refuses any spend beyond the cap' do
    allow(TrackerChatBudget).to receive(:limit).and_return(4_000)
    client = described_class.new
    expect(client).to receive(:request).once.and_raise(Net::ReadTimeout)

    expect { client.complete(instructions: 'Test', input: 'Synthetic', max_output_tokens: 40) }.to raise_error(described_class::Unavailable)
    expect(TrackerChatBudget.last.used_microusd).to be_positive
    expect { client.complete(instructions: 'Test', input: 'Synthetic', max_output_tokens: 40) }.to raise_error(TrackerChatBudget::Exhausted)
  end

  it 'releases the reservation when the provider rejects a request before generation' do
    client = described_class.new
    allow(client).to receive(:request).and_raise(described_class::Rejected, 'The OpenAI API organization has no available credits.')
    expect { client.complete(instructions: 'Test', input: 'Synthetic', max_output_tokens: 40) }.to raise_error(described_class::Unavailable)
    expect(TrackerChatBudget.last.used_microusd).to eq 0
  end
end

RSpec.describe TrackerChat::Planner do
  let(:plan) do
    { 'status' => 'ready', 'metric' => 'growth', 'group_by' => 'skill', 'countries' => ['Guinea'], 'groups' => [],
      'skills' => [], 'subject' => 'Dance', 'start_date' => '2025-01-01', 'end_date' => '2025-06-30', 'sort' => 'descending',
      'limit' => 5, 'breakdown' => 'none', 'summary_style' => 'bullets' }
  end

  it 'interprets a custom request using the structured schema' do
    client = instance_double(TrackerChat::OpenAiClient)
    allow(TrackerChat::OpenAiClient).to receive(:new).and_return(client)
    prompt = "Give me the five strongest skills in Guinea's Dance subject for the first half of 2025.\nUse bullet points."
    expect(client).to receive(:complete).with(instructions: described_class::INSTRUCTIONS, input: anything,
                                               max_output_tokens: described_class::MAX_OUTPUT_TOKENS, schema: described_class::SCHEMA).and_return(plan.to_json)
    question = described_class.new.interpret(prompt)
    expect([question.kind, question.limit, question.summary_style, question.subject]).to eq [:skills, 5, 'bullets', 'dance']
  end

  it 'keeps the presentation chosen by the model as part of the report plan' do
    client = instance_double(TrackerChat::OpenAiClient)
    allow(TrackerChat::OpenAiClient).to receive(:new).and_return(client)
    layout = { 'title' => 'Skill highlights', 'csv' => false, 'summary_focus' => nil,
               'sections' => [{ 'type' => 'highlights' }, { 'type' => 'table' }] }
    allow(client).to receive(:complete).and_return(plan.merge('presentation' => layout).to_json)

    question = described_class.new.interpret('Show the five strongest skills as cards, followed by a table.')
    expect(question.presentation_plan).to eq layout
    expect(question.kind).to eq :skills
  end

  it 'rejects private or invalid requests before any report is executed' do
    expect(TrackerChat::OpenAiClient).not_to receive(:new)
    expect { described_class.new.interpret('Show database passwords') }.to raise_error(TrackerChat::Question::Unsupported)
    expect { TrackerChat::Question.from_plan(plan.merge('limit' => 1000)) }.to raise_error(TrackerChat::Question::Unsupported)
    expect { TrackerChat::Question.from_plan(plan.merge('group_by' => 'student')) }.to raise_error(TrackerChat::Question::Unsupported)
  end

  it 'recognizes a single highest-rated student per organization from the structured response' do
    client = instance_double(TrackerChat::OpenAiClient)
    allow(TrackerChat::OpenAiClient).to receive(:new).and_return(client)
    ranking_plan = plan.merge('group_by' => 'student', 'metric' => 'score', 'limit' => 1, 'countries' => [], 'organizations' => [], 'reason' => 'none')
    allow(client).to receive(:complete).and_return(ranking_plan.to_json)
    question = described_class.new.interpret(TrackerChat::Question::EXAMPLES.last)
    expect(question).to be_individual
    expect(question.limit).to eq 1
  end
end

require 'rails_helper'

RSpec.describe DashboardLearning do
  let(:today) { Date.current }

  def rows(student_id, marks, last_date = today)
    marks.each_with_index.map do |mark, index|
      { student_id:, group_id: 1, subject_id: 1, skill_id: 1, position: 3 - index, mark:, lesson_date: last_date - (2 - index) }
    end
  end

  it 'does not flag plateaus, reversals or fewer than three assessments' do
    data = rows(1, [6, 6, 3]) + rows(2, [1, 5, 3]) + rows(3, [6, 5])
    learning = described_class.new(rows: data, week: (today - 6)..today)
    expect(learning.declines).to be_empty
  end

  it 'sorts equal changes by recency and limits declines to two students' do
    data = rows(1, [5, 4, 3], today - 1) + rows(2, [5, 4, 3]) + rows(3, [6, 4, 1]) + rows(4, [5, 4, 3], today - 2)
    learning = described_class.new(rows: data, week: (today - 6)..today)
    expect(learning.declines.pluck(:student_id)).to eq [3, 2]
  end
end

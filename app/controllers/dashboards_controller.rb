class DashboardsController < HtmlController
  after_action :verify_policy_scoped, only: :overview

  def show
    authorize :dashboard
    prepare_chat
  end

  def overview
    authorize :dashboard
    @chapter = policy_scope(Chapter).joins(:organization)
                                    .where(deleted_at: nil, organizations: { deleted_at: nil })
                                    .find_by(id: current_user.preferred_chapter_id)
    return unless @chapter

    response.headers['Cache-Control'] = 'private, no-store'
    @dashboard = ChapterDashboard.new(chapter: @chapter)
  end

  def ask
    authorize :dashboard, :show?
    prepare_chat
    return report_error('Sign in with an authorized MindLeaps staff account to run reports.', :forbidden) unless @chat_access
    return report_error('Reporting chat is currently unavailable.', :service_unavailable) unless @chat_enabled

    @report = build_report
    @answer = TrackerChat::Summary.new.generate(@report)
    render_report
  end

  rescue_from TrackerChat::Question::Unsupported do |e|
    report_error(e.message, :unprocessable_content)
  end

  rescue_from TrackerChat::OpenAiClient::Unavailable do |e|
    report_error(e.message, :service_unavailable)
  end

  rescue_from TrackerChatBudget::Exhausted do
    report_error('The chatbot has reached its monthly spending threshold. It will reopen at the start of the next UTC month.', :too_many_requests)
  end

  rescue_from TrackerChatBudget::InvalidLimit do
    report_error('The monthly reporting budget is misconfigured.', :service_unavailable)
  end

  private

  def build_report
    @chat_question = TrackerChat::Question.validate_prompt!(params[:chat_question])
    TrackerChat::Summary.ensure_budget!
    question = @local_preview ? TrackerChat::Question.new(@chat_question) : TrackerChat::Planner.new.interpret(@chat_question)
    options = { question:, organizations: chat_organizations }
    options[:student_scope] = policy_scope(Student) if question.individual?
    TrackerChat::Report.new(**options)
  end

  def report_error(message, status)
    @chat_error = message
    render_report(status:)
  end

  def render_report(status: :ok)
    if request.headers['X-Tracker-Report'] == '1'
      render partial: 'report_outcome', status:
    else
      render :show, status:
    end
  end

  def prepare_chat
    response.headers['Cache-Control'] = 'private, no-store'
    @local_preview = TrackerChat::Summary.local_only?
    @chat_enabled = TrackerChat::Summary.configured? || @local_preview
    @chat_access = policy(:dashboard).ask? && TrackerChat::Workspace.signed_in?(current_user, session)
  end

  def chat_organizations
    @chat_organizations ||= if current_user.global_administrator?
                              Organization.where(deleted_at: nil)
                            else
                              staff_roles = current_user.roles.where(name: %w[admin teacher], resource_type: 'Organization')
                              Organization.where(id: staff_roles.select(:resource_id), deleted_at: nil)
                            end
  end
end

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

    @dashboard = ChapterDashboard.new(chapter: @chapter, group_id: params[:group_id], subject_id: params[:subject_id])
  end

  def ask
    authorize :dashboard, :show?
    prepare_chat
    unless @chat_access
      @chat_error = 'Sign in with an authorized MindLeaps staff account to run reports.'
      return render_report(status: :forbidden)
    end
    unless @chat_enabled
      @chat_error = 'Reporting chat is currently unavailable.'
      return render_report(status: :service_unavailable)
    end

    @year = params[:report_year] if params[:report_year].is_a?(String) && params[:report_year].match?(/\A\d{4}\z/)
    @subject = params[:report_subject].to_s if @subjects.include?(params[:report_subject])
    @chat_question = TrackerChat::Question.validate_prompt!(params[:chat_question])
    TrackerChat::Summary.ensure_budget!
    question = if @local_preview
                 TrackerChat::Question.new(@chat_question)
               else
                 TrackerChat::Planner.new.interpret(@chat_question)
               end

    options = { question:, organizations: chat_organizations, year: @year, subject: @subject }
    options[:student_scope] = policy_scope(Student) if question.individual?
    report = TrackerChat::Report.new(**options)
    @summary = TrackerChat::Summary.new.generate(report) if TrackerChat::Presentation.summary_requested?(question)
    @report = report
    render_report
  rescue TrackerChat::Question::Unsupported => error
    @chat_error = error.message
    render_report(status: :unprocessable_content)
  rescue TrackerChatBudget::Exhausted
    @chat_error = 'The chatbot has reached its monthly spending threshold. It will reopen at the start of the next UTC month.'
    render_report(status: :too_many_requests)
  rescue TrackerChat::OpenAiClient::Unavailable => error
    @chat_error = error.message
    @report = report
    @summary = report&.local_summary
    render_report(status: :service_unavailable)
  rescue TrackerChatBudget::InvalidLimit
    @chat_error = 'The monthly reporting budget is misconfigured.'
    render_report(status: :service_unavailable)
  end

  private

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
    return unless @chat_access && @chat_enabled

    @subjects = TrackerChat::Report.subjects(chat_organizations)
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

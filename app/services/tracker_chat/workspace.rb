module TrackerChat
  module Workspace
    SESSION_KEY = :tracker_chat_workspace

    def self.domain
      ENV.fetch('TRACKER_CHAT_WORKSPACE_DOMAIN', 'mindleaps.org').downcase.strip
    end

    def self.verified?(auth)
      profile = auth.dig('extra', 'raw_info')
      profile && profile['email_verified'] == true && profile['hd'].to_s.downcase == domain &&
        auth['provider'] == 'google_oauth2' && auth['uid'].present? && workspace_email?(profile['email'])
    end

    def self.signed_in?(user, session)
      user.provider == 'google_oauth2' && user.uid.present? && workspace_email?(user.email) &&
        session[SESSION_KEY] == [user.id, user.uid, domain]
    end

    def self.workspace_email?(email)
      domain.present? && email.to_s.match?(/\A[^@\s]+@#{Regexp.escape(domain)}\z/i)
    end
  end
end

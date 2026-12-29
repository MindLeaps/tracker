# MindLeaps Tracker
![CI](https://github.com/MindLeaps/tracker/workflows/CI/badge.svg) [![security](https://hakiri.io/github/MindLeaps/tracker/master.svg)](https://hakiri.io/github/MindLeaps/tracker/master)
[![Coverage Status](https://coveralls.io/repos/github/MindLeaps/tracker/badge.svg?branch=master)](https://coveralls.io/github/MindLeaps/tracker?branch=master)

This software is responsible for keeping track of Students in the field and their progress in MindLeaps programs.

## Getting started

### Without Docker

1. Install the Ruby version that's listed in the .ruby-version file. You can also use version managers such as RVM or rbenv.
2. Install Postgres
3. In the tracker directory run `bundle install` to install all the dependencies
4. Create an empty `.env` file. You can leave it empty and refer to the `skipping auth` section below
5. Seed the database by running `rake db:seed`
6. Run the app by running `./bin/dev`
7. Test with `rake test`

### Using Docker

You can use docker as well but it can be fiddly. There is a docker-compose file that sets up the web container and the database but you will have to figure out the environments on your own. 
This workflow should be improved.

1. Install Docker on your machine

2. Run `docker-compose up`
    
3. To seed the database, ssh into the web container and run `rake db:seed`

Finally, point your browser to http://localhost:3000

You can test the application by running the following inside the Docker container:
```sh
rake test
```

### Skipping auth

To enable login without auth, uncomment the following in `application_controller.rb`. This will skip auth in development

    ```
    /app/controllers/base_controller.rb
    
      # Uncomment this to skip authentication in development
      # def authenticate_user!
      #   return true if Rails.env.development?
      #
      #   raise SecurityError
      # end
      #
      # def current_user
      #   raise SecurityError unless Rails.env.development?
      #
      #   user = User.find_or_create_by!(email: 'test@example.com')
      #   user.add_role :super_admin
      #   user
      # end
    ```

### Dashboard reporting pilot

Sign in with a verified MindLeaps Google Workspace account that has a teacher or administrator role in Tracker. The dashboard uses the Workspace identity from the sign-in session, so sign out and back in after installing the pilot. `TRACKER_CHAT_WORKSPACE_DOMAIN` defaults to `mindleaps.org`.

1. Apply the database migrations with `bundle exec rails db:migrate`.
2. In your local `.env`, set `OPENAI_API_KEY` to a key from your OpenAI API project. Set `TRACKER_CHAT_MONTHLY_LIMIT_USD` to the spending limit you want. The default is USD 5.00.
3. Restart Tracker and open **Ask Tracker** on the dashboard. Write or paste a report request. Combine scores, changes in marks, graded lessons, attendance, mark counts and assessed student counts. Group by country, organization, chapter, group, skill or year. Request a single ranking or restart it within each country, organization, chapter or group. Include subject, dates, countries, organizations, chapters, groups or skills in the question to narrow the report.

For example, ask “Who is the top student in each country by average performance? Include total lessons.” A country winner is selected across all accessible organizations mapped to that country. Unmapped organizations are excluded from country rankings. Each distinct lesson with a valid grade counts once, even with several skill marks. Average performance uses the mean of all eligible marks for a student. Attendance is the fraction of enrolled student-lesson pairs with a recorded grade. Attendance cannot be grouped or filtered by skill. Cross-country aggregate score comparisons use shared subjects, skills and mark scales. Activity counts include all eligible grades matching the filters. Only students with at least one eligible grade enter rankings. Growth requires assessments on at least two dates in the same group, subject and skill.

Age bands and gender are available for aggregate scores and student counts only. Results with fewer than five contributing students are suppressed, with complementary suppression before demographic filtering. Named rankings require staff access and always stay local. Reports allow up to 20 results per ranking and 500 displayed rows including breakdowns.

Set `TRACKER_CHAT_LOCAL_ONLY=1` in development to try the original sample questions, charts, and exports without an OpenAI request. Workspace sign-in and organization permissions still apply. Custom report instructions require the OpenAI connection. Leave this setting unset for live API usage.

For an older local database with missing organization countries, set `TRACKER_CHAT_LEGACY_COUNTRIES='{"organization-mlid":"RW"}'` in `.env`, using the organization's actual MLID and two-letter country code. Reports prefer the stored country fields when they are available.

Tracker sends the validated staff-written question to OpenAI for interpretation into a restricted report schema. For up to 60 aggregate rows the model formats the answer as a single HTML fragment. Ask for a table, bullet list or short comparison. Rails allows only basic formatting tags, removes attributes and resolves anonymous references locally. Charts appear on request. Expand **Report data** to check the original figures. Larger reports, local previews and student rankings use the local data table directly. Omit actual student names, identifying information, and credentials from questions. The model has no database access. Tracker validates the plan and calculates reports in PostgreSQL using the signed-in user's organization permissions. Named student rankings are also restricted to that user's permitted student records. They are calculated, summarized and displayed within Tracker. Student identities and individual marks are excluded from OpenAI requests and the chatbot CSV export. For aggregate summaries, only anonymous row references, approved aggregate measures, formatting preferences and fixed report metadata are sent to OpenAI. The monthly limit applies to both interpretation and aggregate summary calls. Tracker reserves part of the budget at twice the published Standard token rates, then adjusts the balance to the usage OpenAI reports. It stops when another reservation would take usage past 90% of the configured amount and starts a new budget at the beginning of each UTC month. If OpenAI rejects requests for insufficient quota, check the API project's billing and available credits.

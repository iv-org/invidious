# Who can remove videos from their watch history (`allow_clear_watch_history`).
#
# While it is true (the default), every account can clear its history or
# remove a video from it, as before. While it is false, only the `admins`
# (matched without regard to case) can: for every other account, the server
# refuses (403) each route that removes videos from the history:
# - `GET` and `POST /clear_watch_history` (confirmation page and form);
# - `POST /watch_ajax?action=mark_unwatched` (history page buttons);
# - `DELETE /api/v1/auth/history/:id` and `DELETE /api/v1/auth/history`.
# The buttons and links of these routes aren't shown either.
#
# Unchanged, whatever the setting:
# - recording (`watch_history` preference, `/watch_ajax?action=mark_watched`,
#   `POST /api/v1/auth/history/:id`): turning the preference off stops the
#   recording, it doesn't remove anything;
# - imports (`/data_control`, `POST /api/v1/auth/import/invidious`) only
#   add videos: they are merged with the history as it is in the database
#   when they are written (`Database::Users.add_to_watch_history`), so
#   nothing recorded in the meantime is dropped;
# - deleting the account (`/delete_account`, own CSRF token): it deletes the
#   account row, its watch history with it, and its sessions. It is not a
#   way to edit the history, and is left to the account holder.
#
# Administrators are exempt: they keep every route for their own history.
# The setting is instance-wide; administrators change it in their
# preferences (`Invidious::AdminSettings`), the other accounts can't.
module Invidious::WatchHistory
  extend self

  # The error shown when a removal is refused (locale key)
  REFUSED = "watch_history_removal_disabled"
  # The same, in the JSON errors (API, `/watch_ajax?redirect=false`)
  REFUSED_MESSAGE = "Removing videos from the watch history is disabled on this instance."

  # Whether *user* can remove videos from their own watch history
  def removal_allowed?(user : Invidious::User?, config : Config = CONFIG) : Bool
    return false if user.nil?
    return true if config.allow_clear_watch_history
    return Invidious::RestrictedMode.admin?(user, config)
  end
end

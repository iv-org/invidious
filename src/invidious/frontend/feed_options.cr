# Choices of the feed selects of the preferences page (`default_home`,
# `feed_menu[n]` and their administrator defaults).
module Invidious::Frontend::FeedOptions
  extend self

  # Values the selects can submit (besides "", the search page)
  KNOWN = {"Popular", "Trending", "Subscriptions", "Playlists"}

  # Number of feed menu slots. It doesn't depend on the pages that are
  # currently available: a disabled page must not drop the slots after it
  # when unrelated preferences are saved.
  def slot_count(logged_in : Bool) : Int32
    return logged_in ? 4 : 2
  end

  # Options of a select: the *available* ones, plus the *saved* value when
  # it isn't available (e.g. a page disabled by the administrator), marked
  # unavailable. It stays selected, so saving unrelated preferences doesn't
  # replace it; the routes fall back when it can't be served.
  # Returns `{value, available}` tuples.
  def choices(available : Enumerable(String), saved : String?) : Array(Tuple(String, Bool))
    choices = available.map { |option| {option, true} }
    if saved && KNOWN.includes?(saved) && !available.includes?(saved)
      choices << {saved, false}
    end
    return choices
  end

  # Label of an option. *blank* is the label of "" (the search page).
  def label(locale : String?, option : String, available : Bool, blank : String) : String
    name = I18n.translate(locale, option.blank? ? blank : option)
    return available ? name : I18n.translate(locale, "preferences_option_unavailable", name)
  end
end

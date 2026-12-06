# InfoExceptions are for displaying information to the user.
#
# An InfoException might or might not indicate that something went wrong.
# Historically Invidious didn't differentiate between these two options, so to
# maintain previous functionality InfoExceptions do not print backtraces.
class InfoException < Exception
end

# An import that stopped part way: a playlist being imported was deleted
# before all of its videos were added. That playlist is gone, with the
# videos already imported into it (deleted with it); the other data the
# import had already written is kept, the rest of the import isn't done.
class ImportInterruptedException < InfoException
  # The title of the deleted playlist (as imported: not HTML-safe)
  getter playlist_title : String

  # The message, plain text (for the API)
  def initialize(@playlist_title : String)
    super(
      "The playlist \"#{@playlist_title}\" was deleted while it was being imported: " \
      "that playlist and the videos already imported into it are gone. " \
      "The import was interrupted: the other data it had already imported is kept, the rest was not imported."
    )
  end

  # The translation key of the HTML page, with the title as `x`
  TRANSLATION_KEY = "preferences_import_interrupted"
end

# Exception used to hold the bogus UCID during a channel search.
class ChannelSearchException < InfoException
  getter channel : String

  def initialize(@channel)
  end
end

# Exception used to hold the name of the missing item
# Should be used in all parsing functions
class BrokenTubeException < Exception
  getter element : String

  def initialize(@element)
  end

  def message
    return "Missing JSON element \"#{@element}\""
  end
end

# Exception threw when an element is not found.
class NotFoundException < InfoException
end

class VideoNotAvailableException < Exception
end

# Exception used to indicate that the JSON response from YT is missing
# some important informations, and that the query should be sent again.
class RetryOnceException < Exception
end

# Exception for invalid video IDs.
class InvalidVideoID < InfoException
  getter id : String?

  def initialize(@id)
  end

  def message
    return "Invalid video ID '#{id}'"
  end
end

class RedditIsDeprecated < InfoException
  def message
    return "Reddit comments have been removed from Invidious."
  end
end

class SearchRequiresAgeVerification < InfoException
end

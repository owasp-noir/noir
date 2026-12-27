# A concern reads its own constants, not those of the class including it.
module Pingable
  extend ActiveSupport::Concern
  PREFIX = 'concern-seg'
  included do
    namespace(PREFIX) { get('ping') { 1 } }
  end
end

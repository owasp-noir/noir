class Routes < Hanami::Routes
  get %Q{/items/\x61}, to: 'items.show'
end

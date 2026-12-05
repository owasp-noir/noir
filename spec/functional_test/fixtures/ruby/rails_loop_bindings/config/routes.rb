Rails.application.routes.draw do
  # A block param used as a bare expression, not only as `#{name}`.
  %w[ping status health].each do |name|
    get name, to: "system##{name}"
  end

  # A hash literal binds both params; `scope`, `module:` and `as:` read them.
  { "v1" => "tables/v1", "v2" => "tables/v2" }.each do |ver, mod|
    scope ver, module: mod, as: "t#{ver}" do
      resources :tables, only: :index
    end
  end

  %i[sym_a sym_b].each do |n|
    get n, to: "fam#one"
  end

  # Interpolation only: already unrolled before.
  %w[kw_a kw_b].each do |n|
    get "/kw/#{n}", to: "fam#two"
  end

  { hp1: "fam#hone", hp2: "fam#htwo" }.each do |path, dest|
    get path, to: dest
  end

  %w[o1 o2].each do |a|
    scope a do
      %w[p q].each do |b|
        get b, to: "fam#nest"
      end
    end
  end

  namespace :ns do
    %w[inner1 inner2].each do |n|
      get n, to: "fam#in_ns"
    end
  end

  %w[ol1 ol2].each { |n| get n, to: "fam#oneline" }

  FAM_PATHS = %w[c1 c2]
  FAM_PATHS.each do |n|
    get n, to: "fam#cconst"
  end

  lpaths = %w[lv1 lv2]
  lpaths.each do |n|
    get n, to: "fam#lvar"
  end

  %w[res_a res_b].each do |r|
    resources r, only: :index, controller: "fam"
  end

  %w[ei1 ei2].each_with_index do |n, i|
    get n, to: "fam#idx"
  end

  (1..2).each do |i|
    get "r#{i}", to: "fam#range"
  end

  { "hs1" => "x1", "hs2" => "x2" }.each do |seg, name|
    scope seg do
      get "item", to: "fam#sc_each"
    end
  end

  %w[rk1 rk2].each do |seg|
    get seg => "fam#rocket"
  end

  %w[photo video].each do |kind|
    get "#{kind.pluralize}/recent", to: "fam#recent"
  end

  # Two loops with the same param name stay separate.
  %w[s1 s2].each do |n|
    get n, to: "fam#same"
  end
  %w[s3].each do |n|
    get n, to: "fam#same"
  end

  # An inner block that rebinds the name hides the outer value.
  %w[sh1].each do |n|
    scope n do
      [Settings.extra].each do |n|
        get n, to: "fam#shadow"
      end
      get "in", to: "fam#shadow"
    end
  end

  # Values only runtime knows: nothing is guessed.
  [Settings.home_page, :news].each do |page|
    get page, to: "fam#one"
  end
  TWICE = %w[t1 t2]
  TWICE = %w[t3]
  TWICE.each do |n|
    get n, to: "fam#one"
  end
  grown = %w[g1]
  grown << "g2"
  grown.each do |n|
    get n, to: "fam#one"
  end
  %w[up1 up2].each do |n|
    get n.upcase, to: "fam#one"
  end

  # A body that reassigns its param reads the new value from then on; a
  # later loop with the same param name is bound again.
  %w[n1 n2].each do |n|
    n = "x_#{n}"
    get n, to: "fam#one"
  end
  %w[n3].each do |n|
    get n, to: "fam#one"
  end
  %w[m1].each do |m|
    m << "_y"
    get m, to: "fam#one"
  end
end

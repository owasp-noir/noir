defmodule SegmentPlug.MixProject do
  use Mix.Project

  def project do
    [app: :segment_plug, version: "0.1.0", deps: deps()]
  end

  defp deps do
    [{:plug, "~> 1.16"}, {:bandit, "~> 1.5"}]
  end
end

defmodule Loops.MixProject do
  use Mix.Project

  def project do
    [app: :loops, version: "0.1.0", deps: deps()]
  end

  defp deps do
    [{:phoenix, "~> 1.7.1"}]
  end
end

module Admin
  class BaseController < ApplicationController
    layout "admin"
    before_action :check_bootstrap_status

    private

    def check_bootstrap_status
      return if Setting.baseline_imported?

      flash.now[:warning] = "GemGuard has no completed baseline. Import one from Settings before using the proxy."
    end
  end
end

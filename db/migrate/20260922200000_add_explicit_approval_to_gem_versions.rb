class AddExplicitApprovalToGemVersions < ActiveRecord::Migration[8.1]
  def change
    add_column :gem_versions, :explicitly_approved, :boolean, null: false, default: false
  end
end

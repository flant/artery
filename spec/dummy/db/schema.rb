# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[7.2].define(version: 2026_12_22_132000) do
  create_table "artery_messages", force: :cascade do |t|
    t.string "version"
    t.string "model", null: false
    t.string "action", null: false
    t.text "data", null: false
    t.datetime "created_at"
    t.bigint "publication_index"
    t.index ["model", "publication_index"], name: "index_artery_messages_on_model_and_publication_index", unique: true
    t.index ["model"], name: "index_artery_messages_on_model"
  end

  create_table "artery_model_infos", force: :cascade do |t|
    t.string "model", null: false
    t.bigint "latest_index", default: 0, null: false
    t.bigint "last_published_id", default: 0, null: false
    t.index ["model"], name: "index_artery_model_infos_on_model", unique: true
  end

  create_table "artery_subscription_infos", force: :cascade do |t|
    t.string "service", null: false
    t.string "model", null: false
    t.boolean "synchronization_in_progress", default: false
    t.integer "synchronization_page"
    t.string "subscriber"
    t.integer "latest_index"
    t.datetime "synchronization_heartbeat"
  end

  create_table "recipients", force: :cascade do |t|
    t.string "uuid"
    t.string "name"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "sources", force: :cascade do |t|
    t.string "uuid"
    t.string "name"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["uuid"], name: "index_sources_on_uuid", unique: true
  end
end

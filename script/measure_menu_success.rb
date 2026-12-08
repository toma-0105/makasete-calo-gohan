require_relative "../config/environment"

# 献立生成の成功率を計測する（#378）
# 何回目の生成で合計カロリーが目標の90〜100%に収まったかを、目標カロリー別に集計してMarkdownの表で出力する
# あわせて、アプリが採用する献立の主食の内訳（カロリーに占める割合・炭水化物量・倍率）も出力する（#379）
# 計測条件: アレルギー・お気に入りなし（すべての料理が候補）
# 実行方法: docker compose exec web bin/rails runner script/measure_menu_success.rb

# 計測する目標カロリー（kcal）。Issueの例に、小柄な人の目標になりやすい1200を足している
TARGET_CALORIES_LIST = [ 1200, 1500, 2000, 2500, 3200 ].freeze
# 目標カロリー1つあたりの計測回数
TRIALS_PER_TARGET = 100
# 上限回数と許容範囲の下限はアプリ本体の定数を参照し、本体を変えたときに計測とずれないようにする
MAX_ATTEMPTS = MenuCalorieRangeSelectorService::MAX_ATTEMPTS
MIN_CALORIE_RATIO = MenuCalorieRangeSelectorService::MIN_CALORIE_RATIO
# 主食の倍率の内訳に並べる倍率（アプリ本体の倍率の候補すべて）
PORTION_SCALES = MenuGeneratorService::PORTION_SCALES_BY_TYPE.values.flatten.uniq.sort.freeze
# 割合（0〜1）をパーセントに直すための係数
PERCENT = 100

# 1回の計測結果
# result: 何回目で範囲内に収まったか（収まらなければ :over / :under）
# menu: アプリが採用する献立（収まった献立、収まらなければ最も目標に近い献立）
Trial = Struct.new(:result, :menu)

def total_calories(menu)
  menu.values.flatten.sum(&:calories)
end

def staples_in(menu)
  menu.values.flatten.select { |meal| meal.category == "staple" }
end

# MenuCalorieRangeSelectorService#generate の再試行ループを再現し、何回目で範囲内に収まったかと採用する献立を返す
# （本体は回数を返さないため）
# 収まらなかった場合は、本体と同じく「最も目標に近い献立」を採用し、
# それが目標を超えていれば :over、目標の90%に届かなければ :under とする
# 本体の判定方法を変えたら、ここも合わせて直す
def run_trial(target_calories)
  menus = []
  (1..MAX_ATTEMPTS).each do |attempt|
    menu = MenuGeneratorService.new(target_calories: target_calories).generate
    return Trial.new(attempt, menu) if total_calories(menu).between?(target_calories * MIN_CALORIE_RATIO, target_calories)

    menus << menu
  end

  closest_menu = menus.min_by { |menu| (target_calories - total_calories(menu)).abs }
  Trial.new(total_calories(closest_menu) > target_calories ? :over : :under, closest_menu)
end

# 1日の合計カロリーに占める主食のカロリーの割合（計測回数での平均）
def average_staple_calorie_share(trials)
  shares = trials.map { |trial| staples_in(trial.menu).sum(&:calories).fdiv(total_calories(trial.menu)) }
  shares.sum / shares.size
end

# 1日に食べる主食の炭水化物量（g、計測回数での平均）。倍率を掛けた量で数える
def average_staple_carbohydrate(trials)
  trials.sum do |trial|
    staples_in(trial.menu).sum { |meal| meal.meal_master.carbohydrate.to_f * meal.portion_scale }
  end / trials.size
end

# 選ばれた主食のうち、各倍率が占める割合
def staple_scale_shares(trials)
  scales = trials.flat_map { |trial| staples_in(trial.menu).map(&:portion_scale) }
  PORTION_SCALES.map { |scale| scales.count(scale).fdiv(scales.size) }
end

def percent(ratio)
  "#{(ratio * PERCENT).round}%"
end

def markdown_row(label, cells)
  "| #{label} | #{cells.join(" | ")} |"
end

def print_table_header(label)
  puts markdown_row(label, TARGET_CALORIES_LIST.map { |target_calories| "#{target_calories}kcal" })
  puts markdown_row("---", Array.new(TARGET_CALORIES_LIST.size, "---"))
end

# 目標カロリーごとに、計測回数分の結果を集める
trials_by_target = TARGET_CALORIES_LIST.index_with do |target_calories|
  Array.new(TRIALS_PER_TARGET) { run_trial(target_calories) }
end
# 目標カロリーごとに { 何回目で成功したか => 件数 } を集計する（失敗は :over / :under => 件数）
results = trials_by_target.transform_values { |trials| trials.map(&:result).tally }

# 成功率は料理データの件数と主食の倍率上限で変わるため、計測時点の値も出力する
puts "料理データ: #{MealMaster.count}件 / 主食の倍率上限: #{MenuGeneratorService::STAPLE_MAX_PORTION_SCALE}倍 / 目標カロリーごとに#{TRIALS_PER_TARGET}回計測"
puts
print_table_header("何回目で成功")
(1..MAX_ATTEMPTS).each do |attempt|
  puts markdown_row("#{attempt}回目", results.values.map { |tally| tally.fetch(attempt, 0) })
end
puts markdown_row("失敗（目標を超えた）", results.values.map { |tally| tally.fetch(:over, 0) })
puts markdown_row("失敗（目標の90%に届かない）", results.values.map { |tally| tally.fetch(:under, 0) })

puts
print_table_header("主食（アプリが採用する献立）")
puts markdown_row("カロリーに占める割合（平均）", trials_by_target.values.map { |trials| percent(average_staple_calorie_share(trials)) })
puts markdown_row("炭水化物量（1日・平均）", trials_by_target.values.map { |trials| "#{average_staple_carbohydrate(trials).round}g" })
scale_shares = trials_by_target.values.map { |trials| staple_scale_shares(trials) }
PORTION_SCALES.each_with_index do |scale, index|
  puts markdown_row("#{scale}倍で選ばれた割合", scale_shares.map { |shares| percent(shares[index]) })
end

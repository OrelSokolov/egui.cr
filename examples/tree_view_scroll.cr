# egui-cr TreeView scroll demo — «скролл» как переход между строками:
#  - колесо мыши над деревом шагает курсор по строкам (щелчок = строка,
#    как стрелки ↑/↓); вьюпорт дерева следует за курсором;
#  - левое дерево :default — пунктирная рамка скользит по строкам и
#    ПОМЕЧАЕТ БУДУЩИЙ активный элемент: ничего не активируется само —
#    Enter/Space/клик подтверждают (кнопка сверху переключает в
#    :immediate);
#  - правое дерево :immediate — рамок нет: лист, на который попал
#    курсор, сразу становится активным/синим, как по клику; вьюпорт
#    прыгает мгновенно.

require "../src/egui/driver_selector"

class TreeScrollApp < Egui::App
  @immediate = false
  @selected = {"", ""}

  def update(ctx : Egui::Context) : Nil
    ctx.central_panel do |ui|
      if ui.button(@immediate ? ":immediate — мгновенно, без пунктира"
                              : ":default — пунктир, плавный переход")
           .clicked?
        @immediate = !@immediate
      end
      ui.columns(2) do |(left, right)|
        left.tree_view("left",
          scroll_mode: @immediate ? :immediate : :default) do |t|
          t.node("src", default_open: true) do |sub|
            (1..40).each do |i|
              sub.leaf("file_#{i}.cr", selected: @selected[0] == "file_#{i}") do
                @selected = {"file_#{i}", @selected[1]}
              end
            end
          end
          (1..40).each do |i|
            t.leaf("root_#{i}.md", selected: @selected[0] == "root_#{i}") do
              @selected = {"root_#{i}", @selected[1]}
            end
          end
        end
        right.tree_view("right", scroll_mode: :immediate) do |t|
          t.node("src", default_open: true) do |sub|
            (1..40).each do |i|
              sub.leaf("file_#{i}.cr", selected: @selected[1] == "file_#{i}") do
                @selected = {@selected[0], "file_#{i}"}
              end
            end
          end
          (1..40).each do |i|
            t.leaf("root_#{i}.md", selected: @selected[1] == "root_#{i}") do
              @selected = {@selected[0], "root_#{i}"}
            end
          end
        end
      end
    end
  end
end

Egui.run(TreeScrollApp.new, title: "egui-cr — tree scroll")

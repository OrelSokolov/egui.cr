# egui layering (layers.rs): a paint/interaction layer = Order + owner id
# + numeric z. Background = panels; Middle = windows; Foreground =
# popups/menus/modals; Tooltip = tooltips. Paint order, hit-test
# priority and hover occlusion all follow z — an Order is just a named
# default z (custom z may span the full Int32 domain — the document's
# CSS z-index rides the same axis, from `z-index: -2147483648` up; the
# command sort falls back to a comparison sort when the values leave
# the dense [0, MAX_LAYER_Z] window).

module Egui
  # The dense layer window of the app vocabulary (panels → tooltips):
  # the fast counting sort covers [0, MAX_LAYER_Z]; values outside it
  # (CSS z-index in documents) sort by comparison, order preserved.
  MAX_LAYER_Z = 100

  # Where dropdown menus, popups and modals ride — high enough to sit
  # above windows, one notch below the Tooltip ceiling.
  POPUP_LAYER_Z = 99

  # The document content domain base (the value `Html::DOC_BASE_Z`
  # builds its CSS paint-order bands from — duplicated as a literal
  # because the painter compiles standalone): clip brackets treat
  # everything at/above it as DOCUMENT z-lifts, which stay INSIDE an
  # ancestor's overflow clip — only the app popup window escapes.
  DOC_PAINT_BASE_Z = 1_000_000_000

  enum Order
    Background
    Middle
    Foreground
    Tooltip

    # The Order's default z — the numeric layer a LayerId on this Order
    # sits at unless it was given an explicit z.
    def z : Int32
      case self
      in Background then 0
      in Middle    then 50
      in Foreground then POPUP_LAYER_Z
      in Tooltip   then MAX_LAYER_Z
      end
    end
  end

  struct LayerId
    getter order : Order
    getter id : Id
    # Numeric layer (0..MAX_LAYER_Z). Higher z paints later and wins
    # hit-tests; `order` remains for grouping rules (modal blocking,
    # popup close-on-outside-click).
    getter z : Int32

    def initialize(@order : Order, @id : Id, z : Int32? = nil)
      # the given z stays raw (full Int32 domain — CSS z-index rides
      # it); only a missing z falls back to the Order's default
      @z = z || @order.z
    end

    def self.background : LayerId
      new(Order::Background, Id.from("background"))
    end

    def ==(other : LayerId) : Bool
      order == other.order && id == other.id
    end

    def hash(hasher)
      hasher = order.value.hash(hasher)
      id.value.hash(hasher)
    end

    def inspect(io : IO) : Nil
      io << "LayerId(" << order << ", z=" << z << ")"
    end
  end
end

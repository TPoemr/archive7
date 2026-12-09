#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  /// 主窗口；用于幂等激活（重复 activate 时只呈现，不重建）。
  GtkWindow* window;
  /// 窗口控制通道（最小化 / 最大化 / 关闭 / 拖动 / 缩放）。
  FlMethodChannel* window_channel;

  /// 拖动状态：按下时记录的指针位置与窗口位置，后续按位移增量移动。
  gboolean dragging;
  gint drag_pointer_x;
  gint drag_pointer_y;
  gint drag_window_x;
  gint drag_window_y;

  /// 缩放状态：按下时记录的指针位置与窗口几何。
  gboolean resizing;
  GdkWindowEdge resize_edge;
  gint resize_pointer_x;
  gint resize_pointer_y;
  gint resize_window_x;
  gint resize_window_y;
  gint resize_window_w;
  gint resize_window_h;
  /// 用户是否主动关闭过窗口；为真时后续激活不再新建窗口。
  gboolean window_closed_by_user;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// 取窗口在根坐标系中的位置与尺寸。
static void my_window_geometry(GtkWindow* window, gint* x, gint* y, gint* w, gint* h) {
  *x = 0;
  *y = 0;
  *w = 0;
  *h = 0;
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  if (gdk_window != nullptr) {
    gint ox = 0, oy = 0;
    if (gdk_window_get_origin(gdk_window, &ox, &oy)) {
      *x = ox;
      *y = oy;
    }
  }
  gtk_window_get_size(window, w, h);
}

// 取当前指针在根坐标系中的位置。
//
// GTK3 的 begin_move_drag / begin_resize_drag 需要按下时的根坐标，
// 而 Flutter 侧只传方法名，因此这里在原生侧查询当前指针位置。
static void my_pointer_root_position(GtkWindow* window, gint* x, gint* y) {
  *x = 0;
  *y = 0;
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  if (gdk_window == nullptr) return;
  GdkDisplay* display = gdk_window_get_display(gdk_window);
  if (display == nullptr) return;
  GdkSeat* seat = gdk_display_get_default_seat(display);
  if (seat == nullptr) return;
  GdkDevice* pointer = gdk_seat_get_pointer(seat);
  if (pointer == nullptr) return;
  // 取指针在「根坐标系」中的位置。gdk_window_get_device_position 返回的是
  // 相对窗口的坐标，与 my_window_geometry 的根坐标混用会导致拖动时窗口跳动。
  // gdk_device_get_position 的第二、三个参数才是根坐标。
  GdkScreen* screen = nullptr;
  gdk_device_get_position(pointer, &screen, x, y);
}

// 是否为原生 Wayland 会话。
//
// Wayland 不允许客户端通过 gtk_window_move() 自行移动顶层窗口。
// 这种情况下必须把移动/缩放请求交给合成器处理。
static gboolean my_display_is_wayland(GtkWindow* window) {
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  if (gdk_window == nullptr) return FALSE;
  GdkDisplay* display = gdk_window_get_display(gdk_window);
  if (display == nullptr) return FALSE;
  const gchar* name = gdk_display_get_name(display);
  return name != nullptr && g_str_has_prefix(name, "wayland");
}

// 窗口控制通道：把 Flutter 自绘标题栏的按钮映射到 GTK 窗口操作。
static void my_window_channel_method_call(FlMethodChannel* channel,
                                           FlMethodCall* method_call,
                                           gpointer user_data) {
  GtkWindow* window = GTK_WINDOW(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (strcmp(method, "minimize") == 0) {
    gtk_window_iconify(window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "toggleMaximize") == 0) {
    if (gtk_window_is_maximized(window)) {
      gtk_window_unmaximize(window);
    } else {
      gtk_window_maximize(window);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "close") == 0) {
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    // destroy 信号会把 window 置空并标记为用户主动关闭
    gtk_widget_destroy(GTK_WIDGET(window));
  } else if (strcmp(method, "beginMove") == 0) {
    gint rx = 0, ry = 0;
    my_pointer_root_position(window, &rx, &ry);
    MyApplication* app = MY_APPLICATION(
        g_object_get_data(G_OBJECT(window), "a7-app"));
    if (my_display_is_wayland(window)) {
      // 原生 Wayland：交给合成器接管拖动，客户端不自行移动窗口。
      if (app != nullptr) app->dragging = FALSE;
      gtk_window_begin_move_drag(window, 1, rx, ry, GDK_CURRENT_TIME);
    } else if (app != nullptr) {
      // X11：手动跟踪指针，规避交互式拖动在部分 XWayland 环境的阻塞。
      app->dragging = TRUE;
      app->drag_pointer_x = rx;
      app->drag_pointer_y = ry;
      // 拖动只需要窗口原点，不要写入 resize 专用字段。
      gint w = 0, h = 0;
      my_window_geometry(window, &app->drag_window_x, &app->drag_window_y,
                         &w, &h);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "moveTo") == 0) {
    MyApplication* app = MY_APPLICATION(
        g_object_get_data(G_OBJECT(window), "a7-app"));
    if (app != nullptr && app->dragging) {
      gint rx = 0, ry = 0;
      my_pointer_root_position(window, &rx, &ry);
      const gint dx = rx - app->drag_pointer_x;
      const gint dy = ry - app->drag_pointer_y;
      gtk_window_move(window, app->drag_window_x + dx, app->drag_window_y + dy);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "endMove") == 0) {
    MyApplication* app = MY_APPLICATION(
        g_object_get_data(G_OBJECT(window), "a7-app"));
    if (app != nullptr) app->dragging = FALSE;
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "beginResize") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    const gchar* edge = (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_STRING)
                            ? fl_value_get_string(args)
                            : nullptr;
    GdkWindowEdge e = GDK_WINDOW_EDGE_SOUTH_EAST;
    if (edge != nullptr) {
      if (strcmp(edge, "north") == 0) {
        e = GDK_WINDOW_EDGE_NORTH;
      } else if (strcmp(edge, "south") == 0) {
        e = GDK_WINDOW_EDGE_SOUTH;
      } else if (strcmp(edge, "east") == 0) {
        e = GDK_WINDOW_EDGE_EAST;
      } else if (strcmp(edge, "west") == 0) {
        e = GDK_WINDOW_EDGE_WEST;
      } else if (strcmp(edge, "northWest") == 0) {
        e = GDK_WINDOW_EDGE_NORTH_WEST;
      } else if (strcmp(edge, "northEast") == 0) {
        e = GDK_WINDOW_EDGE_NORTH_EAST;
      } else if (strcmp(edge, "southWest") == 0) {
        e = GDK_WINDOW_EDGE_SOUTH_WEST;
      }
    }
    gint rx = 0, ry = 0;
    my_pointer_root_position(window, &rx, &ry);
    MyApplication* app = MY_APPLICATION(
        g_object_get_data(G_OBJECT(window), "a7-app"));
    if (my_display_is_wayland(window)) {
      if (app != nullptr) app->resizing = FALSE;
      gtk_window_begin_resize_drag(window, e, 1, rx, ry, GDK_CURRENT_TIME);
    } else if (app != nullptr) {
      // X11：手动计算缩放，所有边缘都具有一致行为。
      app->resizing = TRUE;
      app->resize_edge = e;
      app->resize_pointer_x = rx;
      app->resize_pointer_y = ry;
      my_window_geometry(window, &app->resize_window_x, &app->resize_window_y,
                         &app->resize_window_w, &app->resize_window_h);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "resizeTo") == 0) {
    MyApplication* app = MY_APPLICATION(
        g_object_get_data(G_OBJECT(window), "a7-app"));
    if (app != nullptr && app->resizing) {
      gint rx = 0, ry = 0;
      my_pointer_root_position(window, &rx, &ry);
      const gint dx = rx - app->resize_pointer_x;
      const gint dy = ry - app->resize_pointer_y;
      gint x = app->resize_window_x;
      gint y = app->resize_window_y;
      gint w = app->resize_window_w;
      gint h = app->resize_window_h;

      switch (app->resize_edge) {
        case GDK_WINDOW_EDGE_NORTH:
          y += dy; h -= dy; break;
        case GDK_WINDOW_EDGE_SOUTH:
          h += dy; break;
        case GDK_WINDOW_EDGE_WEST:
          x += dx; w -= dx; break;
        case GDK_WINDOW_EDGE_EAST:
          w += dx; break;
        case GDK_WINDOW_EDGE_NORTH_WEST:
          x += dx; y += dy; w -= dx; h -= dy; break;
        case GDK_WINDOW_EDGE_NORTH_EAST:
          y += dy; w += dx; h -= dy; break;
        case GDK_WINDOW_EDGE_SOUTH_WEST:
          x += dx; w -= dx; h += dy; break;
        default:
          w += dx; h += dy; break;
      }
      if (w < 320) w = 320;
      if (h < 240) h = 240;
      gtk_window_resize(window, w, h);
      gtk_window_move(window, x, y);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "endResize") == 0) {
    MyApplication* app = MY_APPLICATION(
        g_object_get_data(G_OBJECT(window), "a7-app"));
    if (app != nullptr) app->resizing = FALSE;
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "isMaximized") == 0) {
    g_autoptr(FlValue) value = fl_value_new_bool(gtk_window_is_maximized(window));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(value));
  } else if (strcmp(method, "setTitle") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_STRING) {
      gtk_window_set_title(window, fl_value_get_string(args));
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  fl_method_call_respond(method_call, response, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // 幂等激活。
  //
  // GApplication 在以下场景会多次触发 activate：
  //   1. `local_command_line` 显式调用一次；
  //   2. `g_application_run()` 内部再调用一次；
  //   3. D-Bus / 桌面环境再次激活已运行实例。
  //
  // 若每次都新建窗口，同一进程就会出现**多个窗口**（用户看到
  // 「一次打开多个窗口」）。因此已存在窗口时只做呈现，不重建。
  if (self->window != nullptr) {
    if (GTK_IS_WINDOW(self->window)) {
      gtk_window_present(GTK_WINDOW(self->window));
    }
    return;
  }

  // 用户已主动关闭过窗口：不再凭空新建（避免「点图标又冒出一个窗口」）。
  if (self->window_closed_by_user) {
    return;
  }

  // 窗口创建。
  //
  // 注意：使用 `gtk_window_new()` 而非 `gtk_application_window_new()`。
  // 后者会把窗口登记到 GtkApplication 的窗口列表，在多次 activate 时
  // 容易产生额外的框架窗口。这里由应用自己持有唯一窗口引用，
  // 并用 `gtk_window_set_application()` 关联到 application，
  // 使其随应用一起销毁。
  GtkWindow* window = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
  gtk_window_set_application(window, GTK_APPLICATION(application));
  self->window = window;
  g_printerr("A7TRACE window-created pid=%d ptr=%p\n", (int)getpid(), (void*)window);

  // 窗口装饰策略：无边框（自绘标题栏）。
  //
  // 应用**自带完整的顶部工具栏**（Flutter 侧绘制的 A7TopBar，含品牌区、
  // 面包屑、搜索与主操作按钮）。若再叠加系统装饰，窗口顶部会出现两条标题栏：
  // 一条是「ARCHIVE 7」居中标题 + 窗口按钮的原生标题栏，与应用自身的工具栏
  // 上下重复，既丑又浪费垂直空间。
  //
  // 因此这里**关闭系统装饰**：由 Flutter 在顶栏右侧自绘最小化 / 最大化 / 关闭
  // 按钮，并通过 `a7/window` 通道驱动 GTK；同时保留窗口标题供任务栏显示。
  //
  // 代价：失去窗口管理器提供的阴影与鼠标边缘缩放——边缘缩放由 Flutter 侧
  // 补一条自绘热区（见 `WindowChrome.startResize`）实现。
  gtk_window_set_decorated(window, FALSE);
  gtk_window_set_title(window, "ARCHIVE 7");

  gtk_window_set_default_size(window, 1440, 900);

  // 应用图标：从打包资源加载（找不到时保持窗口默认图标）
  {
    gchar* icon_path = g_build_filename(
        g_get_current_dir(), "resources", "archive7.png", nullptr);
    if (g_file_test(icon_path, G_FILE_TEST_EXISTS)) {
      GdkPixbuf* app_icon = gdk_pixbuf_new_from_file(icon_path, nullptr);
      if (app_icon != nullptr) {
        gtk_window_set_icon(window, app_icon);
        g_object_unref(app_icon);
      }
    }
    g_free(icon_path);
  }
  // 供窗口通道回调拿到 MyApplication（拖动 / 缩放状态需要）
  g_object_set_data(G_OBJECT(window), "a7-app", self);

  gtk_widget_show(GTK_WIDGET(window));

  // 窗口销毁时清空引用，避免幂等激活时使用悬垂指针。
  //
  // 同时置 `window_closed_by_user`：用户主动关窗后，后续的 D-Bus 激活
  // 不应再凭空新建一个窗口（那会表现为「点图标又冒出一个窗口」）。
  // 真正的「重新启动应用」由桌面环境新起进程完成。
  g_signal_connect(window, "destroy", G_CALLBACK(+[](GtkWidget* w, gpointer data) {
    MyApplication* app = MY_APPLICATION(data);
    app->window = nullptr;
    app->window_closed_by_user = TRUE;
  }), self);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  // 窗口控制通道：供 Flutter 自绘标题栏按钮使用。
  //
  // 通道对象必须与应用同生命周期，因此挂在 MyApplication 上（dispose 时释放），
  // 不能用 g_autoptr 在本函数结束时销毁。
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "a7/window",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->window_channel,
                                            my_window_channel_method_call,
                                            window, nullptr);
  // 注意：这里**不**在 GTK 信号处理器里调用平台通道。
  // `notify::maximized` 会在窗口 realize 阶段触发，此时 Flutter 平台线程
  // 尚未进入事件循环，同步回调会互相等待，导致窗口黑屏且不响应事件。
  // 最大化状态改由 Dart 侧轮询 `isMaximized` 获取。

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     // 注册失败（例如 D-Bus 不可用）：仍然创建窗口，
     // 不能直接退出，否则用户点击图标会「毫无反应」。
     // 注意：local_command_line 返回 TRUE 表示「命令行已处理」，GApplication
     // 会跳过默认的 activate 流程，因此这里必须显式激活，否则没有窗口。
     g_warning("Failed to register: %s", error->message);
     g_application_activate(application);
     *exit_status = 0;
     return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  self->window = nullptr;

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  // FlMethodChannel 没有公开的 unref；通道与应用同生命周期，
  // 这里只断开指针，不做释放（进程退出即回收）。
  self->window_channel = nullptr;
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->window = nullptr;
  self->window_channel = nullptr;
  self->window_closed_by_user = FALSE;
  self->dragging = FALSE;
  self->resizing = FALSE;
  self->resize_edge = GDK_WINDOW_EDGE_SOUTH_EAST;
}

MyApplication* my_application_new() {
  // 不使用 G_APPLICATION_NON_UNIQUE。
  //
  // NON_UNIQUE 允许同一 application-id 注册多个实例，且桌面环境
  // 的每次激活都会走到 `activate` 而不被去重，导致一次启动出现
  // **多个窗口**。默认（唯一实例）语义下，GApplication 会通过 D-Bus
  // 把后续激活转发给已运行实例，配合 activate 内的幂等判断，
  // 始终只保留一个窗口。
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     nullptr));
}

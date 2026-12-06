/* Native GLES3 header router:
 * - On Apple iOS: routes directly to <OpenGLES/ES3/gl.h> and <OpenGLES/ES3/glext.h>.
 * - On Windows headless test builds: provides minimal GL types & no-op stubs so the
 *   complete lifted engine + mods + EOS Co-op can boot and run headless tests locally.
 */
#ifndef ISAAC_COMPAT_GLES3_GL3_H
#define ISAAC_COMPAT_GLES3_GL3_H

#if defined(__APPLE__)
#  include <TargetConditionals.h>
#  if TARGET_OS_IPHONE
#    define GLES_SILENCE_DEPRECATION 1
#    include <OpenGLES/ES3/gl.h>
#    include <OpenGLES/ES3/glext.h>
#  else
#    define GL_SILENCE_DEPRECATION 1
#    include <OpenGL/gl3.h>
#    include <OpenGL/gl3ext.h>
#  endif
#  ifndef GL_LUMINANCE
#    define GL_LUMINANCE 0x1909
#  endif
#  ifndef GL_LUMINANCE_ALPHA
#    define GL_LUMINANCE_ALPHA 0x190A
#  endif
#else
#  include <stdint.h>
#  include <stddef.h>
typedef unsigned int   GLenum;
typedef unsigned char  GLboolean;
typedef unsigned int   GLbitfield;
typedef signed char    GLbyte;
typedef short          GLshort;
typedef int            GLint;
typedef int            GLsizei;
typedef unsigned char  GLubyte;
typedef unsigned short GLushort;
typedef unsigned int   GLuint;
typedef float          GLfloat;
typedef float          GLclampf;
typedef double         GLdouble;
typedef intptr_t       GLintptr;
typedef ptrdiff_t      GLsizeiptr;
typedef char           GLchar;
typedef int64_t        GLint64;
typedef uint64_t       GLuint64;
typedef struct __GLsync *GLsync;
#  define GL_FALSE 0
#  define GL_TRUE  1
#  define GL_NO_ERROR 0
#  define GL_RGBA 0x1908
#  define GL_RGB 0x1907
#  define GL_LUMINANCE 0x1909
#  define GL_LUMINANCE_ALPHA 0x190A
#  define GL_UNSIGNED_BYTE 0x1401
#  define GL_UNSIGNED_SHORT 0x1403
#  define GL_UNSIGNED_INT 0x1405
#  define GL_FLOAT 0x1406
#  define GL_TRIANGLES 0x0004
#  define GL_TRIANGLE_STRIP 0x0005
#  define GL_TEXTURE_2D 0x0DE1
#  define GL_FRAMEBUFFER 0x8D40
#  define GL_RENDERBUFFER 0x8D41
#  define GL_ARRAY_BUFFER 0x8892
#  define GL_ELEMENT_ARRAY_BUFFER 0x8893
#  define GL_STATIC_DRAW 0x88E4
#  define GL_DYNAMIC_DRAW 0x88E8
#  define GL_STREAM_DRAW 0x88E0
#  define GL_FRAGMENT_SHADER 0x8B30
#  define GL_VERTEX_SHADER 0x8B31
#  define GL_COMPILE_STATUS 0x8B81
#  define GL_LINK_STATUS 0x8B82
#  define GL_INFO_LOG_LENGTH 0x8B84
#  define GL_TEXTURE0 0x84C0
#  define GL_UNPACK_ALIGNMENT 0x0CF5
#  define GL_DEPTH_COMPONENT24 0x81A6
#  define GL_COLOR_ATTACHMENT0 0x8CE0
#  define GL_DEPTH_ATTACHMENT 0x8D00
#  define GL_FRAMEBUFFER_COMPLETE 0x8CD5
#  define GL_FRAMEBUFFER_BINDING 0x8CA6
#  define GL_RENDERBUFFER_BINDING 0x8CA7
#  define GL_ACTIVE_TEXTURE 0x84E0
#  define GL_TEXTURE_BINDING_2D 0x8069
#  define GL_CURRENT_PROGRAM 0x8B8D
#  define GL_MAX_TEXTURE_SIZE 0x0D33
#  define GL_MAX_VERTEX_ATTRIBS 0x8869
#  define GL_VENDOR 0x1F00
#  define GL_RENDERER 0x1F01
#  define GL_VERSION 0x1F02
#  define GL_EXTENSIONS 0x1F03
#  define GL_SHADING_LANGUAGE_VERSION 0x8B8C
#  define GL_NUM_EXTENSIONS 0x821D
#  define GL_BLEND 0x0BE2
#  define GL_DEPTH_TEST 0x0B71
#  define GL_CULL_FACE 0x0B44
#  define GL_SCISSOR_TEST 0x0C11
#endif

#endif

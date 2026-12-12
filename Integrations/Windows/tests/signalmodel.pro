QT += core gui testlib
CONFIG += c++20 console testcase
CONFIG -= app_bundle
TARGET = tst_signalmodel
SOURCES += tst_signalmodel.cpp ../src/SignalModel.cpp ../src/TrayIconRenderer.cpp
HEADERS += ../src/SignalModel.h ../src/TrayIconRenderer.h
DEFINES += GOLDEN_PATH=\\\"$$PWD/golden/lamp_golden.jsonl\\\"

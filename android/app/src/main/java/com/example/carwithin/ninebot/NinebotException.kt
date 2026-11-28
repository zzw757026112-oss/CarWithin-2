package com.example.carwithin.ninebot

/** 九号 BLE 协议层异常，message 直接用于界面提示。 */
class NinebotException(message: String, cause: Throwable? = null) : Exception(message, cause)

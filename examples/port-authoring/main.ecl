# The spawned task's scope joins its resources and tasks if any operation
# raises an error.
(
 tutorial.counter [] port.open `counter set
 counter tutorial.increment 3 port.call io.pp
 counter tutorial.increment 4 port.call io.pp

 counter tutorial.echo [] port.begin `exchange set
 exchange tutorial.input port.endpoint wrap
 (dup [1 2 3 4] stream.write port.finish) cat @spawn `writer set
 exchange tutorial.output port.endpoint `output set
 # This example knows that the output is four bytes long. A production
 # collector needs an explicit limit, and it must also detect an early EOF.
 [] (dup len 4 <) (output 4 stream.read cat) while io.pp
 output 4 stream.read io.pp
 writer task.await result.or-raise pop
 exchange port.await
 exchange port.close
 counter port.close
) @spawn task.await result.or-raise pop

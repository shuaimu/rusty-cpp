struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn eat(d: D) {
    println!("{}", 10);
}

fn run(c: bool) {
    let x = D { id: 1 };
    let y = D { id: 2 };
    if c {
        eat(y);
    } else {
        println!("{}", 20);
    }
    println!("{}", 0);
}

// A variable moved on one path only is dropped at scope end on the other.
fn main() {
    run(true);
    run(false);
}
